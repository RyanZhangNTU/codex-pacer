using System;
using System.Collections.Generic;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;
using CodexPacer.Windows;
using Forms = System.Windows.Forms;

internal static class TaskbarPresentationChecks
{
    internal static async Task Run()
    {
        await using var engine = new EngineClient();
        await engine.StartAsync(Environment.ProcessPath!, true, "alert");
        using var presence = new DisplayPresence(observe: false);
        var source = TrayScreen.Read();
        var display = PresentationTestDisplay.Current;
        var monitor = display?.Monitor.Bounds ?? source.Monitor;
        var work = display?.Monitor.Work ?? source.WorkArea;
        uint dpi = display != null ? (uint)Math.Round(display.Scale * 96) : source.Dpi;
        var bar = new MotionBounds(work.Left, work.Bottom, work.Right - work.Left, 40);
        var primary = new TaskbarAnchor(new(work.Left + bar.Width * .2, bar.Y, 20, 20), IslandEdge.Bottom, bar, monitor, work, dpi);
        var extra = primary with { Icon = primary.Icon with { X = work.Left + bar.Width * .8 } };
        DispatcherTimer? deadline = null;
        TimeSpan delay = TimeSpan.Zero;
        string? opened = null;
        double now = 10, renderingMilliseconds = 0;
        var appearance = new AppearanceFixture();
        var glass = new GlassFixture();
        var window = new IslandWindow(engine, true, false, presence: presence, appearanceSource: appearance,
            presentationClock: () => now, backdropFactory: _ => glass,
            screenGeometry: display == null ? null : () => display.Geometry, openConversation: (_, row) =>
            { opened = row.Id; return Task.FromResult(true); })
        {
            AllowClose = true, TaskbarIconAnchor = uid => uid == 1 ? primary : extra,
            ManualTaskbarFrameInterval = TimeSpan.FromSeconds(1.0 / 60),
            AlertDeadlineStarting = timer => { deadline = timer; delay = timer.Interval; timer.Interval = TimeSpan.FromDays(1); }
        };
        // Send input through the window and button handlers without moving the real pointer.
        window.Shell.IsHitTestVisible = false;
        var preferences = new DesktopPreferences { TaskbarMode = true, ShowInFullscreen = true, IslandAppearance = "classic",
            DisplayMode = "notch", IslandHideMode = "always", IslandExpandMode = "hover" };
        var ui = UiText.For(false);
        var header = new EngineHeader(0, null, new Dictionary<string, int>(), null, null, null, false);
        var row = new EngineTaskRow("taskbar-fixture", "codex", "Synthetic conversation", "", null, null, null,
            "completed", "checkmark.circle", null, "GPT", null, null, false, null, null, 0, true, false, false, null, false);
        var rule = new EngineAlertRule(0x444444, .5);
        var tone = new EngineAlertTone(new Dictionary<string, int> { ["completed"] = 0x55aa55 }, 0xffffff, 0xffffff,
            0xcccccc, 0x999999, 0x888888, rule, rule);
        var alert = new EngineTaskAlert("completed", row.Id, "centered", row.Title, "Codex", "codex", "Completed", "Task completed",
            0, [new("status"), new("model", "GPT"), new("speed", "20"), new("time", "5s")], false, [], "Task completed");
        ulong sequence = 0;
        void Snapshot(bool notice = false, bool unread = false, int rows = 1) => window.ReceiveSnapshot(new(1, "snapshot", ++sequence, true, sequence,
            [], [], [], [], notice ? [new("notice-" + sequence, "completed", row.Title, "", Alert: alert)] : [], 0, 0, null, false,
            new(Enumerable.Range(0, rows).Select(i => row with { Id = i == 0 ? row.Id : row.Id + "-" + i, Unread = unread }).ToArray(),
                3, 3, 1, header, rows.ToString(), CanMarkRead: unread),
            ActivityLinks: [new(row.Id, row.Provider, "link-" + row.Id)], AlertPalette: new(tone, tone)));
        void Click(uint uid, long time) => window.ToggleTaskbarPanel(uid, uid == 1 ? primary : extra, time);
        void Escape() => PresentationInput.KeyDown(window, Key.Escape);
        void Hover(bool inside) => window.Shell.RaiseEvent(new MouseEventArgs(Mouse.PrimaryDevice, Environment.TickCount)
            { RoutedEvent = inside ? Mouse.MouseEnterEvent : Mouse.MouseLeaveEvent });
        Forms.ContextMenuStrip Menu(bool taskbar) => TrayMenu.Create(ui, taskbar, window.TaskbarPanelOpen, window.CanMarkAllRead,
            () => window.ToggleTaskbarPanel(2, extra, 0, fromMenu: true), window.Reveal, window.MarkAllReadAsync, window.RefreshAsync,
            () => { }, () => { });
        string[] Labels(Forms.ContextMenuStrip menu) => menu.Items.Cast<Forms.ToolStripItem>()
            .Select(item => item is Forms.ToolStripSeparator ? "" : item.Text ?? "").ToArray();
        string[] TaskbarLabels(bool open) =>
            [ui.Text(open ? "menu_bar.close_panel" : "menu_bar.open_panel"), ui.Text("activity.mark_all_read"), "",
                ui.Text("common.refresh"), ui.Text("common.settings_menu"), "", ui.Text("common.quit")];
        IntPtr Handle() => new WindowInteropHelper(window).Handle;
        ScreenRectangle Bounds()
        {
            Check(GetWindowRect(Handle(), out var bounds), "The flyout has a native rectangle");
            return bounds;
        }
        void Advance(double milliseconds, double? renderDelta = null)
        {
            now += milliseconds / 1000;
            renderingMilliseconds += renderDelta ?? milliseconds;
            window.AdvanceTaskbarMotion(TimeSpan.FromMilliseconds(renderingMilliseconds));
        }
        void StartEntrance() { Advance(16); Advance(16); }
        bool HasTint(Color color, double opacity) => window.Shell.Background is SolidColorBrush brush
            && brush.Color == color && Math.Abs(brush.Opacity - opacity) < .0001;
        void CheckFrame(TaskbarAnchor anchor, double width, double height, double slide = 0)
        {
            var expected = anchor.Frame(width, height);
            var side = anchor.TowardTaskbar;
            expected = expected with { X = expected.X + side.X * slide, Y = expected.Y + side.Y * slide };
            var actual = window.VisibleScreenBounds;
            Check(Math.Abs(expected.X - actual.X) < 1 && Math.Abs(expected.Y - actual.Y) < 1
                && Math.Abs(expected.Width - actual.Width) < 1 && Math.Abs(expected.Height - actual.Height) < 1,
                $"Expected tray frame {expected} at {anchor.Dpi} DPI, got {actual}.");
        }
        void CheckPanel(TaskbarAnchor anchor, double slide = 0) => CheckFrame(anchor, window.LogicalTarget.Width, window.LogicalTarget.Height, slide);

        try
        {
            window.ApplyPreferences(preferences); window.StartTaskbarPresentation(); Snapshot();
            Check(!window.IsVisible && !window.ShowsHiddenIsland, "A closed Taskbar window has neither a collapsed bar nor a hover line");
            using (var menu = Menu(false))
                Check(Labels(menu).SequenceEqual([ui.Text("windows.show_island"), ui.Text("common.settings"), ui.Text("common.quit")]),
                    "The island menu keeps its three original entries");
            using (var menu = Menu(true))
                Check(Labels(menu).SequenceEqual(TaskbarLabels(false)) && !menu.Items[1].Enabled,
                    "The closed Taskbar menu has seven entries and disables Mark All Read");

            Click(1, 0);
            Advance(30); Advance(35); Advance(4, renderDelta: 0);
            Check(window.Shell.Opacity == 0, "The first, slow and duplicate rendering ticks keep the panel transparent");
            Advance(16);
            Check(window.Shell.Opacity == 0, "The first normal rendering interval starts the fade at zero");
            Advance(50);
            Check(Math.Abs(window.Shell.Opacity - .578125) < .001, "The entrance clock excludes the time spent waiting for frames");
            Escape(); Advance(141);

            Click(1, 0);
            Advance(40); Advance(40); Advance(39);
            Check(window.Shell.Opacity == 0, "Slow rendering holds the entrance until its timeout");
            Advance(2, renderDelta: 40);
            Check(window.Shell.Opacity == 0, "The timeout also starts the fade at zero");
            Advance(50);
            Check(Math.Abs(window.Shell.Opacity - .578125) < .001, "Slow rendering cannot hold the entrance past its timeout");
            Escape(); Advance(141);

            Click(1, 0);
            Advance(32); Escape(); Advance(200);
            Check(!window.IsVisible && !window.TaskbarPanelOpen, "Closing during the hold cancels the transparent entrance");

            foreach (var (edge, rect) in new (IslandEdge, MotionBounds)[]
            {
                (IslandEdge.Top, new(work.Left, work.Top - 40, bar.Width, 40)), (IslandEdge.Bottom, bar),
                (IslandEdge.Left, new(work.Left - 40, work.Top, 40, work.Bottom - work.Top)),
                (IslandEdge.Right, new(work.Right, work.Top, 40, work.Bottom - work.Top))
            })
            {
                var anchor = primary with { Edge = edge, Taskbar = rect, Icon = new(rect.X + rect.Width / 2, rect.Y + rect.Height / 2, 20, 20) };
                int placements = window.TaskbarBoundsApplications;
                window.ToggleTaskbarPanel(1, anchor, 0);
                Check(window.Shell.Opacity == 0 && window.TaskbarBoundsApplications == placements + 1, "Opening places the HWND once before the fade");
                var bounds = Bounds(); int measures = window.PanelMeasures;
                CheckPanel(anchor, anchor.SlidePixels);
                StartEntrance();
                Advance(50);
                Check(Math.Abs(window.Shell.Opacity - .578125) < .001, "Opening eases out over 200 ms");
                CheckPanel(anchor, anchor.SlidePixels * (1 - window.Shell.Opacity));
                Advance(151);
                Check(window.Shell.Opacity == 1 && Bounds() == bounds && window.PanelMeasures == measures, "The panel settles at full opacity without moving or measuring the HWND");
                CheckPanel(anchor);
                Escape();
                Check(!window.TaskbarPanelOpen && window.IsVisible && !window.Expanded.IsHitTestVisible
                    && (GetWindowLongPtr(Handle(), -20).ToInt64() & 0x08000020) == 0x08000020,
                    "Closing disables input and activation immediately while the panel is still drawn");
                Advance(70);
                Check(window.IsVisible && Math.Abs(window.Shell.Opacity - .125) < .001, "The close fade runs for 140 ms");
                Advance(71);
                Check(!window.IsVisible && Bounds() == bounds && window.TaskbarBoundsApplications == placements + 1,
                    "The closing panel hides without another bounds application");
            }

            Click(2, 1000);
            StartEntrance();
            Advance(50);
            var openingBounds = Bounds(); int applications = window.TaskbarBoundsApplications;
            var drawn = window.VisibleScreenBounds; double opacity = window.Shell.Opacity;
            Click(2, 1030);
            Check(!window.TaskbarPanelOpen && window.VisibleScreenBounds == drawn && window.Shell.Opacity == opacity,
                "A tray click reverses an opening panel from its displayed state");
            Advance(20);
            var closingProgress = window.Shell.Opacity; drawn = window.VisibleScreenBounds;
            Check(closingProgress > 0 && closingProgress < opacity, "Reversing towards closed reduces progress");
            Click(2, 1050);
            Check(window.TaskbarPanelOpen && window.VisibleScreenBounds == drawn && window.Shell.Opacity == closingProgress,
                "A tray click reverses a closing panel without a jump");
            Advance(20);
            Check(window.Shell.Opacity > closingProgress, "An opening reversal advances on its first rendering tick");
            Advance(200 * (1 - closingProgress) - 19);
            await window.WaitForPresentationAsync();
            Check(window.IsVisible && window.TaskbarPanelOpen && !window.Header.IsVisible && !window.Strip.IsVisible && !window.RecenterButton.IsVisible,
                "Clicking an extra icon opens just the expanded panel");
            CheckPanel(extra);
            Check(window.Shell.Opacity == 1 && Bounds() == openingBounds && window.TaskbarBoundsApplications == applications,
                "A reversed animation finishes in the time remaining and keeps the same HWND");
            double height = window.LogicalTarget.Height;
            Snapshot(rows: 3);
            Check(window.LogicalTarget.Height > height && Bounds() == openingBounds && window.TaskbarBoundsApplications == applications,
                "Growing the open panel only resizes its surface");
            CheckPanel(extra);
            CheckViewportRegion(window, openingBounds);
            Snapshot(notice: true, unread: true);
            Check(!window.ShowingAlert, "The open panel suppresses task alerts");
            using (var menu = Menu(true))
                Check(Labels(menu).SequenceEqual(TaskbarLabels(true)) && menu.Items[1].Enabled,
                    "The open menu offers Close Panel and enables Mark All Read");
            Escape();
            Advance(141);
            Check(!window.IsVisible && !window.TaskbarPanelOpen, "Esc closes the panel");

            Click(1, 2000); StartEntrance(); Advance(100); window.TaskbarDeactivated(2100); Click(1, 2200);
            Check(!window.TaskbarPanelOpen && window.IsVisible, "The deactivation guard also holds during the outgoing fade");
            Advance(141);
            Check(!window.IsVisible, "The click following a deactivation-close leaves the panel closed");
            Click(1, 3000); StartEntrance(); Advance(100); window.TaskbarDeactivated(3100); Click(1, 3501);
            Check(window.TaskbarPanelOpen, "A later click opens the panel after deactivation");
            window.PinButton.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            window.TaskbarDeactivated(3600);
            Check(window.TaskbarPanelOpen, "A pinned panel stays open on deactivation");
            Click(2, 3700);
            Advance(141);
            Check(!window.IsVisible, "A second tray click closes a pinned panel");
            using (var menu = Menu(true)) menu.Items[0].PerformClick();
            Check(window.TaskbarPanelOpen, "Open Panel in the context menu uses the clicked icon");
            StartEntrance(); Advance(201);
            using (var menu = Menu(true)) menu.Items[0].PerformClick();
            Advance(141);
            Check(!window.IsVisible, "Close Panel in the context menu dismisses the panel");

            Snapshot(notice: true);
            int alertPlacements = window.TaskbarBoundsApplications; var alertBounds = Bounds();
            Check(window.Shell.Opacity == 0, "An alert starts transparent");
            CheckFrame(primary, 580, 86, primary.SlidePixels);
            Advance(35); Advance(35);
            Check(window.Shell.Opacity == 0, "An alert holds its start through a slow rendering interval");
            Advance(16);
            Advance(50);
            Check(Math.Abs(window.Shell.Opacity - .578125) < .001, "Alerts use the panel entrance timing");
            Advance(151);
            await window.WaitForPresentationAsync();
            Check(window.IsVisible && window.ShowingAlert && !window.TaskbarPanelOpen && delay == TimeSpan.FromSeconds(5),
                "A closed Taskbar panel allows a five-second alert");
            CheckFrame(primary, 580, 86);
            Hover(true);
            Check(deadline?.IsEnabled == false && window.ShowingAlert && !window.TaskbarPanelOpen,
                "Hover holds the alert without opening the panel");
            Hover(false);
            Check(deadline?.IsEnabled == true && delay == TimeSpan.FromSeconds(1.5), "Leaving the alert resumes dismissal");
            Snapshot(notice: true);
            Check(window.AlertLayers.Children.Count == 2 && window.Shell.Opacity == 1, "An alert replacement cross-fades within the settled surface");
            window.AlertAction.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Check(window.IsVisible && !window.ShowingAlert, "Dismissing an alert keeps only its outgoing visual");
            Advance(70);
            Check(window.IsVisible && Math.Abs(window.Shell.Opacity - .125) < .001, "Alerts use the panel dismissal timing");
            Advance(71);
            await PresentationWait.UntilAsync(() => opened == row.Id, "Clicking the Taskbar alert opens the conversation");
            Check(!window.IsVisible && !window.ShowingAlert && Bounds() == alertBounds && window.TaskbarBoundsApplications == alertPlacements,
                "Clicking the alert dismisses it without moving the HWND");

            window.ApplyPreferences(preferences with { IslandAppearance = "liquidGlass" });
            Click(1, 4000);
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            var glassStart = glass.Frame ?? throw new InvalidOperationException("The glass underlay has no contour");
            Check(glassStart is { FixedWindow: true, Opacity: 0 } && HasTint(Color.FromRgb(11, 12, 14), .72),
                "Taskbar glass disables the native tint and paints the matching dark tint in WPF during the hold");
            StartEntrance();
            Advance(50);
            Check(glass.Frame is { FixedWindow: true } moving && moving.Opacity == window.Shell.Opacity
                && moving.Polygon[1] < glassStart.Polygon[1] && moving.Y == glassStart.Y && moving.Height == glassStart.Height,
                "The glass outline moves and fades inside the fixed HWND with the panel");
            Advance(151);
            appearance.Set(appearance.Current with { Transparency = false });
            await Dispatcher.Yield(DispatcherPriority.ApplicationIdle);
            Check(!window.GlassVisible && HasTint(Colors.Black, 1), "Turning transparency off restores the opaque Taskbar surface");
            appearance.Set(appearance.Current with { Transparency = true });
            await Dispatcher.Yield(DispatcherPriority.ApplicationIdle);
            Escape(); Advance(70);
            Check(glass.Frame is { FixedWindow: true } closing && closing.Opacity == window.Shell.Opacity
                && HasTint(Color.FromRgb(11, 12, 14), .72), "Closing fades the WPF tint and rim with the content");
            Advance(71);

            var lightGlass = preferences with { IslandAppearance = "liquidGlassLight" };
            window.ApplyPreferences(lightGlass);
            Snapshot(notice: true);
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(glass.Frame is { FixedWindow: true, AlertShape: 1 } && HasTint(Color.FromRgb(246, 246, 248), .80),
                "A light Taskbar alert paints the native alert tint in WPF");
            StartEntrance(); Advance(201);
            window.AlertAction.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Advance(141);

            appearance.Set(appearance.Current with { Animations = false });
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Click(1, 4100);
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            CheckPanel(primary);
            Check(glass.Frame is { FixedWindow: true, AlertShape: null } && HasTint(Color.FromRgb(246, 246, 248), .78),
                "A light Taskbar panel paints the matching native panel tint in WPF");
            var contour = glass.Frame?.Polygon ?? throw new InvalidOperationException("The glass underlay has no contour");
            StartEntrance();
            Advance(50);
            CheckPanel(primary);
            Check(glass.Frame is { FixedWindow: true } frame && frame.Polygon.SequenceEqual(contour) && frame.Opacity == window.Shell.Opacity && frame.Opacity is > 0 and < 1,
                "Reduced motion fades the glass and content in place");
            window.ApplyPreferences(lightGlass with { TaskbarMode = false });
            Advance(500);
            await window.WaitForPresentationAsync();
            Check(window.IsVisible && window.ShowsHiddenIsland && window.Shell.Opacity == 1, "Leaving Taskbar stops a flyout animation and restores the island");
            Check(glass.Frame is { FixedWindow: false } && HasTint(Color.FromArgb(1, 0, 0, 0), 1),
                "Island glass keeps its native tint and the original WPF input brush");
            window.ApplyPreferences(preferences);

            window.ApplyPreferences(preferences with { IslandAlertPopups = false });
            Snapshot(notice: true);
            Check(!window.ShowingAlert && !window.IsVisible, "The alert popup preference applies to Taskbar");
            window.ApplyPreferences(preferences with { TaskbarMode = false });
            Advance(500);
            await window.WaitForPresentationAsync();
            Check(window.IsVisible && window.ShowsHiddenIsland, "Leaving Taskbar restores the saved hidden-island policy");
            window.Reveal();
            window.ApplyPreferences(preferences);
            Check(!window.IsVisible && !window.TaskbarPanelOpen, "Entering Taskbar hides an expanded island too");
            window.ApplyPreferences(preferences with { TaskbarMode = false });
            Check(window.IsVisible && window.IsExpandedForAutomation, "Leaving Taskbar restores the island's earlier expansion");
        }
        finally { window.Close(); }
    }

    private static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
    private static void CheckViewportRegion(IslandWindow window, ScreenRectangle canvas)
    {
        IntPtr region = CreateRectRgn(0, 0, 0, 0);
        try
        {
            var face = window.VisibleScreenBounds;
            Check(GetWindowRgn(new WindowInteropHelper(window).Handle, region) > 1
                && PtInRegion(region, (int)(face.Left + face.Width / 2 - canvas.Left), (int)(face.Top + face.Height / 2 - canvas.Top))
                && !PtInRegion(region, (canvas.Right - canvas.Left) / 2, canvas.Bottom - canvas.Top - 1),
                "The solid panel's native region excludes the unused canvas");
        }
        finally { DeleteObject(region); }
    }

    private sealed class GlassFixture : ICompositionBackdrop
    {
        internal BackdropFrame? Frame;
        public IntPtr WindowHandle => IntPtr.Zero;
        public event Action? DeviceRemoved { add { } remove { } }
        public void Apply(BackdropFrame frame) => Frame = frame;
        public void MakeBlack() { }
        public void Hide() { }
        public void Dispose() { }
    }

    [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool GetWindowRect(IntPtr hwnd, out ScreenRectangle bounds);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] private static extern IntPtr GetWindowLongPtr(IntPtr hwnd, int index);
    [DllImport("user32.dll")] private static extern int GetWindowRgn(IntPtr hwnd, IntPtr region);
    [DllImport("gdi32.dll")] private static extern IntPtr CreateRectRgn(int left, int top, int right, int bottom);
    [DllImport("gdi32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool PtInRegion(IntPtr region, int x, int y);
    [DllImport("gdi32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool DeleteObject(IntPtr value);
}
