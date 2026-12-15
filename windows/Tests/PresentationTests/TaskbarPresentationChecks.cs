using System;
using System.Collections.Generic;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation.Peers;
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
        Check(TaskbarInk.IsLight(Colors.White) && TaskbarInk.IsLight(Colors.Yellow)
            && !TaskbarInk.IsLight(Colors.Black) && !TaskbarInk.IsLight(Colors.Navy),
            "High contrast chooses the tray ink against the theme background");
        Check(TrayIcons.EnvironmentChanged(0x0015, IntPtr.Zero, IntPtr.Zero)
            && TrayIcons.EnvironmentChanged(0x001a, new IntPtr(0x0043), IntPtr.Zero)
            && !TrayIcons.EnvironmentChanged(0x001a, IntPtr.Zero, IntPtr.Zero),
            "System color changes and SPI_SETHIGHCONTRAST refresh the tray without a setting name");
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
        var primaryAnchor = primary;
        DispatcherTimer? deadline = null;
        TimeSpan delay = TimeSpan.Zero;
        string? opened = null;
        double now = 10;
        TimeSpan renderingTime = TimeSpan.Zero;
        var appearance = new AppearanceFixture();
        var glass = new GlassFixture();
        int glassCreations = 0;
        var window = new IslandWindow(engine, true, false, presence: presence, appearanceSource: appearance,
            presentationClock: () => now, backdropFactory: _ => { glassCreations++; return glass; },
            screenGeometry: display == null ? null : () => display.Geometry, openConversation: (_, row) =>
            { opened = row.Id; return Task.FromResult(true); })
        {
            AllowClose = true, TaskbarIconAnchor = uid => uid == 1 ? primaryAnchor : extra,
            ManualTaskbarFrameInterval = TimeSpan.FromSeconds(1.0 / 144),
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
            renderingTime += TimeSpan.FromMilliseconds(renderDelta ?? milliseconds);
            window.AdvanceTaskbarMotion(renderingTime);
        }
        void AdvanceRegularFrames(double milliseconds)
        {
            // Leave one or two display intervals for the last tick so it
            // counts as a new frame without reaching the motion cap.
            while (milliseconds > 14) { Advance(7); milliseconds -= 7; }
            Advance(milliseconds);
        }
        void StartEntrance() { Advance(7); Advance(7); Advance(7); }
        int WindowRegion()
        {
            IntPtr region = CreateRectRgn(0, 0, 0, 0);
            Check(region != IntPtr.Zero, "The native region can be inspected");
            try { return GetWindowRgn(Handle(), region); }
            finally { DeleteObject(region); }
        }
        bool HasTint(Color color, double opacity) => window.Shell.Background is SolidColorBrush brush
            && brush.Color == color && Math.Abs(brush.Opacity - opacity) < .0001;
        void CheckFrame(string step, TaskbarAnchor anchor, double width, double height, double slide = 0)
        {
            var expected = anchor.Frame(width, height);
            var side = anchor.TowardTaskbar;
            expected = expected with { X = expected.X + side.X * slide, Y = expected.Y + side.Y * slide };
            var actual = window.VisibleScreenBounds;
            Check(Math.Abs(expected.X - actual.X) < 1 && Math.Abs(expected.Y - actual.Y) < 1
                && Math.Abs(expected.Width - actual.Width) < 1 && Math.Abs(expected.Height - actual.Height) < 1,
                $"{step} ({anchor.Edge} edge, {anchor.Dpi} DPI) expected tray frame {expected}, got {actual}.");
        }
        void CheckPanel(string step, TaskbarAnchor anchor, double slide = 0) =>
            CheckFrame(step, anchor, window.LogicalTarget.Width, window.LogicalTarget.Height, slide);
        void CheckGlassFade(string step, int hides) =>
            Check(window.IsVisible && window.Shell.Opacity is > 0 and < 1 && glass.HideCount == hides
                && glass.Frame is { FixedWindow: true, Visible: true, AlertShape: null } underlay
                && underlay.Opacity == window.Shell.Opacity,
                $"{step} should keep the fixed underlay visible at the panel's opacity");
        void CheckGlassRest(string step, BackdropFrame? beforeClose)
        {
            Check(window.IsVisible && window.TaskbarPanelOpen && window.Shell.Opacity == 1
                && glass.Frame is { FixedWindow: true, Visible: true, AlertShape: null, Opacity: 1 },
                $"{step} should leave the panel and underlay visible at full opacity");
            Check(beforeClose != null && glass.Frame?.SameGeometry(beforeClose) == true,
                $"{step} should restore the original panel contour and window bounds");
        }
        void CheckGlassReopen(string step, long clickAt, BackdropFrame? beforeClose, int hides)
        {
            Check(!window.IsVisible && !window.TaskbarPanelOpen && glass.HideCount > hides && glass.Frame is { Visible: false },
                $"{step} should hide both the panel and the underlay before the next tray click");
            Click(1, clickAt);
            Check(window.IsVisible && window.TaskbarPanelOpen && window.Shell.Opacity == 0
                && glass.Frame is { FixedWindow: true, Visible: true, AlertShape: null, Opacity: 0 },
                $"{step} should show the fixed underlay at zero opacity as soon as the panel reopens");
            int entranceHides = glass.HideCount;
            StartEntrance();
            AdvanceRegularFrames(50);
            CheckGlassFade($"{step} at 50 ms", entranceHides);
            AdvanceRegularFrames(100);
            CheckGlassFade($"{step} at 150 ms", entranceHides);
            AdvanceRegularFrames(51);
            Check(glass.HideCount == entranceHides, $"{step} should keep the underlay visible through the end of the entrance");
            CheckGlassRest($"{step} at rest", beforeClose);
        }
        Task<int> CommandCount() => engine.QueryAsync<int>("taskbarCommandCount");

        async Task InterruptPreparation(Action begin, Action interrupt)
        {
            DispatcherOperation? operation = null;
            void OnVisibilityChanged(object sender, DependencyPropertyChangedEventArgs args)
            {
                if (window.TaskbarPreparing && window.IsVisible && operation == null)
                    operation = window.Dispatcher.BeginInvoke(() =>
                    {
                        Check(window.TaskbarPreparing, "The interruption runs before preparation finishes");
                        interrupt();
                    }, DispatcherPriority.Normal);
            }
            window.IsVisibleChanged += OnVisibilityChanged;
            try
            {
                begin();
                await PresentationWait.UntilAsync(() => operation != null, "The flyout begins preparation");
                await operation!.Task;
            }
            finally { window.IsVisibleChanged -= OnVisibilityChanged; }
        }

        try
        {
            window.ApplyPreferences(preferences with { IslandAppearance = "liquidGlass" }); window.StartTaskbarPresentation();
            await Dispatcher.Yield(DispatcherPriority.SystemIdle);
            Check(window.TaskbarPreparations == 0 && window.PanelBuilds == 0 && glassCreations == 0 && !window.IsVisible,
                "Taskbar preparation waits for the first snapshot");
            var more = window.MoreButton.ContextMenu;
            var moreItems = more.Items.Cast<object>().ToArray();
            bool menuEnabled = more.IsEnabled;
            bool fullscreen = window.FullscreenSuppressed, occluded = window.DecorationsOccluded;
            int commandCount = await CommandCount();
            int activations = 0;
            window.Activated += (_, _) => activations++;
            int fullOpacityFrames = 0, partialOpacityFrames = 0;
            double? fullSlide = null;
            bool inertFrames = true;
            bool? yieldedBeforeBackdrop = null;
            var preparationPeer = UIElementAutomationPeer.CreatePeerForElement(window)!;
            void ObserveShow(object sender, DependencyPropertyChangedEventArgs args)
            {
                if (window.TaskbarPreparing && window.IsVisible)
                    _ = window.Dispatcher.BeginInvoke(() => { yieldedBeforeBackdrop = glassCreations == 0; }, DispatcherPriority.Normal);
            }
            void ObservePreparation(object? sender, EventArgs args)
            {
                if (!window.TaskbarPreparing || !NativeWindowBounds.IsShown(Handle())) return;
                double opacity = window.Shell.Opacity;
                if (opacity == 1) { fullOpacityFrames++; fullSlide = window.ShellOffset.Y; }
                else if (opacity is > 0 and < 1)
                {
                    partialOpacityFrames++;
                    var slide = primary.SlidePixels / primary.Scale * opacity;
                    inertFrames &= fullOpacityFrames >= 2 && fullSlide is double start
                        && Math.Abs(window.ShellOffset.Y - (start - slide)) < .001
                        && glass.Frame is { Visible: false } partialGlass && partialGlass.Opacity == opacity;
                }
                long style = GetWindowLongPtr(Handle(), -20).ToInt64();
                inertFrames &= window.IsVisible && WindowRegion() == 1 && window.Expanded.IsLoaded
                    && window.Expanded.ActualWidth > 0 && window.Expanded.ActualHeight > 0
                    && !window.IsActive && !window.IsKeyboardFocusWithin && GetForegroundWindow() != Handle()
                    && (style & 0x080000A0) == 0x080000A0 && !window.ShowInTaskbar
                    && !window.TaskbarPanelOpen && !window.IsExpandedForAutomation && !window.Expanded.IsAccessible && !window.Expanded.IsHitTestVisible
                    && window.VisibleScreenBounds.IsEmpty && preparationPeer.IsOffscreen()
                    && preparationPeer.GetChildren() is not { Count: > 0 }
                    && !window.ShowingAlert && deadline == null && window.AlertLayers.Children.Count == 0
                    && !more.IsOpen && more.IsEnabled == menuEnabled && more.Items.Cast<object>().SequenceEqual(moreItems)
                    && !window.GlassVisible && glass.Frame?.Visible != true
                    && window.FullscreenSuppressed == fullscreen && window.DecorationsOccluded == occluded;
            }
            window.IsVisibleChanged += ObserveShow;
            CompositionTarget.Rendering += ObservePreparation;
            try
            {
                Snapshot();
                Check(window.PanelBuilds == 0 && !window.IsVisible, "Applying the first snapshot queues preparation at idle");
                await PresentationWait.UntilAsync(() => window.TaskbarPreparations == 1, "The first snapshot prepares the Taskbar flyout");
            }
            finally
            {
                window.IsVisibleChanged -= ObserveShow;
                CompositionTarget.Rendering -= ObservePreparation;
            }
            Check(yieldedBeforeBackdrop == true, "The show slice yields to the dispatcher before initializing glass");
            Check(fullOpacityFrames >= 2 && partialOpacityFrames >= 1 && inertFrames && activations == 0,
                "Preparation renders the opaque and partially faded panel under an empty native region without input, focus or alerts");
            Check(glassCreations == 1 && glass.Frame is { FixedWindow: true, Visible: false, Opacity: 0, Polygon.Length: >= 6 },
                "Preparation initializes the glass in its fixed canvas while the underlay stays hidden");
            Check(!window.IsVisible && !NativeWindowBounds.IsShown(Handle()) && !window.IsActive && !window.TaskbarPreparing
                && WindowRegion() == 0 && !window.TaskbarPanelOpen && !window.ShowingAlert && !more.IsOpen && glass.Frame?.Visible == false
                && more.IsEnabled == menuEnabled && more.Items.Cast<object>().SequenceEqual(moreItems)
                && await CommandCount() == commandCount,
                "Preparation returns the window to hidden without changing the menu or sending engine commands");
            int preparedBuilds = window.PanelBuilds, preparedMeasures = window.PanelMeasures;
            var preparedPage = window.TaskPages.Children[0];
            Check(preparedBuilds > 0 && preparedMeasures == 1
                && Bounds().Left == primary.Canvas(window.LogicalTarget.Width).X, "Preparation builds and measures the panel at icon 1");
            Snapshot();
            await Dispatcher.Yield(DispatcherPriority.SystemIdle);
            Check(window.TaskbarPreparations == 1 && window.PanelBuilds == preparedBuilds && window.PanelMeasures == preparedMeasures,
                "A later snapshot leaves the prepared panel in place");
            Check(!window.IsVisible && !window.ShowsHiddenIsland, "A closed Taskbar window has neither a collapsed bar nor a hover line");
            using (var menu = Menu(false))
                Check(Labels(menu).SequenceEqual([ui.Text("windows.show_island"), ui.Text("common.settings"), ui.Text("common.quit")]),
                    "The island menu keeps its three original entries");
            using (var menu = Menu(true))
                Check(Labels(menu).SequenceEqual(TaskbarLabels(false)) && !menu.Items[1].Enabled,
                    "The closed Taskbar menu has seven entries and disables Mark All Read");

            Click(1, 0);
            Check(window.Shell.Opacity == 0, "The first open after preparation starts transparent");
            Check(glassCreations == 1 && glass.Frame is { FixedWindow: true, Visible: true, Opacity: 0 },
                "The first open uses the prepared glass surface");
            CheckPanel("First open after startup preparation", primary, primary.SlidePixels);
            Advance(7); Advance(13.9); Advance(.4, renderDelta: 0); Advance(.4); Advance(30.9);
            Check(window.Shell.Opacity == 0, "Identical and sub-frame duplicate ticks cannot release the hold before another slow frame");
            Advance(13.9); Advance(.4);
            Check(window.Shell.Opacity == 0, "A long interval breaks the streak and a duplicate cannot extend it");
            Advance(20.8);
            Check(window.Shell.Opacity == 0, "Two normal intervals can span two and three display frames and start the fade at zero");
            bool? reusedPreparation = null;
            void ObserveFirstOpen(object? sender, EventArgs args)
            {
                if (reusedPreparation == null && window.TaskbarPanelOpen && window.Shell.Opacity > 0)
                    reusedPreparation = window.Expanded.IsVisible && ReferenceEquals(window.TaskPages.Children[0], preparedPage)
                        && window.PanelMeasures == preparedMeasures;
            }
            CompositionTarget.Rendering += ObserveFirstOpen;
            try
            {
                AdvanceRegularFrames(50);
                Check(Math.Abs(window.Shell.Opacity - .578125) < .001, "The entrance clock excludes the time spent waiting for frames");
                await PresentationWait.UntilAsync(() => reusedPreparation != null, "The first open reaches a visible frame");
            }
            finally { CompositionTarget.Rendering -= ObserveFirstOpen; }
            Check(reusedPreparation == true, "The first visible frame reuses the prepared panel and its measurement");
            Escape(); AdvanceRegularFrames(141);
            window.ApplyPreferences(preferences);

            Click(1, 0);
            Advance(40); Advance(40); Advance(39);
            Check(window.Shell.Opacity == 0, "Slow rendering holds the entrance until its timeout");
            Advance(2, renderDelta: 40);
            Check(window.Shell.Opacity == 0, "The timeout also starts the fade at zero");
            Advance(40);
            double cappedMilliseconds = 1000d / 60;
            double cappedOpacity = 1 - Math.Pow(1 - cappedMilliseconds / 200, 3);
            Check(Math.Abs(window.Shell.Opacity - cappedOpacity) < .001,
                "A single 40 ms tick at 144 Hz can advance the fade by only one sixtieth of a second");
            AdvanceRegularFrames(50 - cappedMilliseconds);
            Check(Math.Abs(window.Shell.Opacity - .578125) < .001, "Slow rendering cannot hold the entrance past its timeout");
            Escape(); AdvanceRegularFrames(141);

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
                CheckPanel("Panel start in the four-edge loop", anchor, anchor.SlidePixels);
                StartEntrance();
                AdvanceRegularFrames(50);
                Check(Math.Abs(window.Shell.Opacity - .578125) < .001, "Opening eases out over 200 ms");
                CheckPanel("Panel 50 ms into the entrance in the four-edge loop", anchor, anchor.SlidePixels * (1 - window.Shell.Opacity));
                AdvanceRegularFrames(150);
                Check(window.Shell.Opacity == 1 && Bounds() == bounds && window.PanelMeasures == measures, "The panel settles at full opacity without moving or measuring the HWND");
                CheckPanel("Settled panel in the four-edge loop", anchor);
                Escape();
                Check(!window.TaskbarPanelOpen && window.IsVisible && !window.Expanded.IsHitTestVisible
                    && (GetWindowLongPtr(Handle(), -20).ToInt64() & 0x08000020) == 0x08000020,
                    "Closing disables input and activation immediately while the panel is still drawn");
                AdvanceRegularFrames(70);
                Check(window.IsVisible && Math.Abs(window.Shell.Opacity - .125) < .001, "The close fade runs for 140 ms");
                AdvanceRegularFrames(70);
                Check(!window.IsVisible && Bounds() == bounds && window.TaskbarBoundsApplications == placements + 1,
                    "The closing panel hides without another bounds application");
            }

            Click(2, 1000);
            StartEntrance();
            AdvanceRegularFrames(50);
            var openingBounds = Bounds(); int applications = window.TaskbarBoundsApplications;
            var drawn = window.VisibleScreenBounds; double opacity = window.Shell.Opacity;
            Click(2, 1030);
            Check(!window.TaskbarPanelOpen && window.VisibleScreenBounds == drawn && window.Shell.Opacity == opacity,
                "A tray click reverses an opening panel from its displayed state");
            Advance(7);
            var closingProgress = window.Shell.Opacity; drawn = window.VisibleScreenBounds;
            Check(closingProgress > 0 && closingProgress < opacity, "Reversing towards closed reduces progress");
            Click(2, 1050);
            Check(window.TaskbarPanelOpen && window.VisibleScreenBounds == drawn && window.Shell.Opacity == closingProgress,
                "A tray click reverses a closing panel without a jump");
            Advance(7);
            Check(window.Shell.Opacity > closingProgress, "An opening reversal advances on its first rendering tick");
            AdvanceRegularFrames(200 * (1 - closingProgress) - 6);
            await window.WaitForPresentationAsync();
            Check(window.IsVisible && window.TaskbarPanelOpen && !window.Header.IsVisible && !window.Strip.IsVisible && !window.RecenterButton.IsVisible,
                "Clicking an extra icon opens just the expanded panel");
            CheckPanel("Settled panel after reversing the close", extra);
            Check(window.Shell.Opacity == 1 && Bounds() == openingBounds && window.TaskbarBoundsApplications == applications,
                "A reversed animation finishes in the time remaining and keeps the same HWND");
            double height = window.LogicalTarget.Height;
            Snapshot(rows: 3);
            Check(window.LogicalTarget.Height > height && Bounds() == openingBounds && window.TaskbarBoundsApplications == applications,
                "Growing the open panel only resizes its surface");
            CheckPanel("Open panel after growing to three rows", extra);
            CheckViewportRegion(window, openingBounds);
            window.TaskbarIconsChanged([TaskbarLayout.PrimaryUid, 2, 3]);
            CheckPanel("Adding a quota preserves the clicked icon", extra);
            window.TaskbarIconsChanged([TaskbarLayout.PrimaryUid]);
            CheckPanel("Switching to one icon moves the open panel to it", primary);
            Snapshot(notice: true, unread: true);
            Check(!window.ShowingAlert, "The open panel suppresses task alerts");
            using (var menu = Menu(true))
                Check(Labels(menu).SequenceEqual(TaskbarLabels(true)) && menu.Items[1].Enabled,
                    "The open menu offers Close Panel and enables Mark All Read");
            Escape();
            AdvanceRegularFrames(141);
            Check(!window.IsVisible && !window.TaskbarPanelOpen, "Esc closes the panel");

            Click(1, 2000); StartEntrance(); AdvanceRegularFrames(100); window.TaskbarDeactivated(2100); Click(1, 2200);
            Check(!window.TaskbarPanelOpen && window.IsVisible, "The deactivation guard also holds during the outgoing fade");
            AdvanceRegularFrames(141);
            Check(!window.IsVisible, "The click following a deactivation-close leaves the panel closed");
            Click(1, 3000); StartEntrance(); AdvanceRegularFrames(100); window.TaskbarDeactivated(3100); Click(1, 3501);
            Check(window.TaskbarPanelOpen, "A later click opens the panel after deactivation");
            window.PinButton.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            window.TaskbarDeactivated(3600);
            Check(window.TaskbarPanelOpen, "A pinned panel stays open on deactivation");
            Click(2, 3700);
            AdvanceRegularFrames(141);
            Check(!window.IsVisible, "A second tray click closes a pinned panel");
            using (var menu = Menu(true)) menu.Items[0].PerformClick();
            Check(window.TaskbarPanelOpen, "Open Panel in the context menu uses the clicked icon");
            StartEntrance(); AdvanceRegularFrames(201);
            using (var menu = Menu(true)) menu.Items[0].PerformClick();
            AdvanceRegularFrames(141);
            Check(!window.IsVisible, "Close Panel in the context menu dismisses the panel");

            Snapshot(notice: true);
            int alertPlacements = window.TaskbarBoundsApplications; var alertBounds = Bounds();
            Check(window.Shell.Opacity == 0, "An alert starts transparent");
            CheckFrame("Alert entrance start", primary, 580, 86, primary.SlidePixels);
            Advance(35); Advance(35);
            Check(window.Shell.Opacity == 0, "An alert holds its start through a slow rendering interval");
            Advance(7); Advance(7);
            AdvanceRegularFrames(50);
            Check(Math.Abs(window.Shell.Opacity - .578125) < .001, "Alerts use the panel entrance timing");
            AdvanceRegularFrames(151);
            await window.WaitForPresentationAsync();
            Check(window.IsVisible && window.ShowingAlert && !window.TaskbarPanelOpen && delay == TimeSpan.FromSeconds(5),
                "A closed Taskbar panel allows a five-second alert");
            CheckFrame("Settled alert", primary, 580, 86);
            Hover(true);
            Check(deadline?.IsEnabled == false && window.ShowingAlert && !window.TaskbarPanelOpen,
                "Hover holds the alert without opening the panel");
            Hover(false);
            Check(deadline?.IsEnabled == true && delay == TimeSpan.FromSeconds(1.5), "Leaving the alert resumes dismissal");
            Snapshot(notice: true);
            Check(window.AlertLayers.Children.Count == 2 && window.Shell.Opacity == 1, "An alert replacement cross-fades within the settled surface");
            window.AlertAction.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Check(window.IsVisible && !window.ShowingAlert, "Dismissing an alert keeps only its outgoing visual");
            AdvanceRegularFrames(70);
            Check(window.IsVisible && Math.Abs(window.Shell.Opacity - .125) < .001, "Alerts use the panel dismissal timing");
            AdvanceRegularFrames(71);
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
            AdvanceRegularFrames(50);
            Check(glass.Frame is { FixedWindow: true } moving && moving.Opacity == window.Shell.Opacity
                && moving.Polygon[1] < glassStart.Polygon[1] && moving.Y == glassStart.Y && moving.Height == glassStart.Height,
                "The glass outline moves and fades inside the fixed HWND with the panel");
            AdvanceRegularFrames(151);
            appearance.Set(appearance.Current with { Transparency = false });
            await Dispatcher.Yield(DispatcherPriority.ApplicationIdle);
            Check(!window.GlassVisible && HasTint(Colors.Black, 1), "Turning transparency off restores the opaque Taskbar surface");
            appearance.Set(appearance.Current with { Transparency = true });
            await Dispatcher.Yield(DispatcherPriority.ApplicationIdle);
            var darkPanel = glass.Frame;
            int hides = glass.HideCount;
            Escape(); AdvanceRegularFrames(70);
            Check(glass.Frame is { FixedWindow: true } closing && closing.Opacity == window.Shell.Opacity
                && HasTint(Color.FromRgb(11, 12, 14), .72), "Closing fades the WPF tint and rim with the content");
            AdvanceRegularFrames(71);
            CheckGlassReopen("Dark glass after Esc", 4010, darkPanel, hides);

            hides = glass.HideCount;
            Click(1, 4020); AdvanceRegularFrames(70);
            Check(!window.TaskbarPanelOpen, "The tray click should start closing the dark glass panel");
            CheckGlassFade("Dark glass halfway through the tray close", hides);
            double reversingOpacity = window.Shell.Opacity;
            Click(1, 4030);
            Check(window.TaskbarPanelOpen && window.Shell.Opacity == reversingOpacity,
                "Reversing the dark glass close should preserve the panel's opacity");
            CheckGlassFade("Dark glass at the reversal", hides);
            AdvanceRegularFrames(50);
            Check(window.Shell.Opacity > reversingOpacity, "The reversed dark glass entrance should increase the panel's opacity");
            CheckGlassFade("Dark glass 50 ms after reversing the close", hides);
            AdvanceRegularFrames(151);
            Check(glass.HideCount == hides, "The dark glass underlay should stay visible throughout the reversal");
            CheckGlassRest("The reversed dark glass entrance", darkPanel);

            hides = glass.HideCount;
            Click(1, 4040); AdvanceRegularFrames(141);
            CheckGlassReopen("Dark glass after a tray close", 4050, darkPanel, hides);
            hides = glass.HideCount;
            window.TaskbarDeactivated(4100); AdvanceRegularFrames(141);
            CheckGlassReopen("Dark glass after deactivation", 4501, darkPanel, hides);
            Escape(); AdvanceRegularFrames(141);

            var lightGlass = preferences with { IslandAppearance = "liquidGlassLight" };
            window.ApplyPreferences(lightGlass);
            Snapshot(notice: true);
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(glass.Frame is { FixedWindow: true, AlertShape: 1 } && HasTint(Color.FromRgb(246, 246, 248), .80),
                "A light Taskbar alert paints the native alert tint in WPF");
            StartEntrance(); AdvanceRegularFrames(201);
            window.AlertAction.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            AdvanceRegularFrames(141);

            Click(1, 4600); StartEntrance(); AdvanceRegularFrames(201);
            var lightPanel = glass.Frame;
            hides = glass.HideCount;
            Click(1, 4700); AdvanceRegularFrames(141);
            CheckGlassReopen("Light glass after a tray close", 4800, lightPanel, hides);
            Escape(); AdvanceRegularFrames(141);

            appearance.Set(appearance.Current with { Animations = false });
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Click(1, 4900);
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            CheckPanel("Reduced-motion glass panel start", primary);
            Check(glass.Frame is { FixedWindow: true, AlertShape: null } && HasTint(Color.FromRgb(246, 246, 248), .78),
                "A light Taskbar panel paints the matching native panel tint in WPF");
            var contour = glass.Frame?.Polygon ?? throw new InvalidOperationException("The glass underlay has no contour");
            StartEntrance();
            AdvanceRegularFrames(50);
            CheckPanel("Reduced-motion glass panel 50 ms into the entrance", primary);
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
            window.CollapseForAutomation();
            Advance(500);
            Snapshot();
            await Dispatcher.Yield(DispatcherPriority.SystemIdle);
            Check(window.TaskbarPreparations == 1, "Island mode does no Taskbar preparation");

            appearance.Set(appearance.Current with { Animations = true });
            await InterruptPreparation(() => window.ApplyPreferences(preferences), () => Click(2, 5000));
            Check(window.IsVisible && window.TaskbarPanelOpen && !window.TaskbarPreparing && window.TaskbarPreparations == 1,
                "Clicking during preparation opens the panel");
            Check(window.Shell.Opacity == 0 && WindowRegion() == 0, "An open that interrupts preparation restores the region and starts transparent");
            CheckPanel("Open on icon 2 during preparation", extra, extra.SlidePixels);
            StartEntrance(); AdvanceRegularFrames(201); Escape(); AdvanceRegularFrames(141);
            await Dispatcher.Yield(DispatcherPriority.SystemIdle);
            Check(window.TaskbarPreparations == 1 && !window.IsVisible, "An interrupted preparation leaves no queued work");

            window.ApplyPreferences(lightGlass);
            int glassBeforeDisplayChange = glassCreations;
            primaryAnchor = primary with { WorkArea = work with { Left = work.Left + 16 } };
            window.RefreshTaskbarAnchor();
            window.RefreshTaskbarAnchor();
            await PresentationWait.UntilAsync(() => window.TaskbarPreparations == 2, "Changing the work area prepares the flyout again");
            window.RefreshTaskbarAnchor();
            await Dispatcher.Yield(DispatcherPriority.SystemIdle);
            Check(!window.IsVisible && window.TaskbarPreparations == 2 && glassCreations == glassBeforeDisplayChange + 1
                && glass.Frame is { FixedWindow: true, Visible: false, Opacity: 0 },
                "A changed display prepares light glass once and leaves both windows hidden");

            appearance.Set(appearance.Current with { Animations = false });
            int preparedPanelMeasures = window.PanelMeasures;
            window.ToggleTaskbarPanel(1, primaryAnchor, 5100);
            Check(window.Shell.Opacity == 0 && window.PanelMeasures == preparedPanelMeasures,
                "A reduced-motion open starts transparent and reuses the prepared measurement");
            Check(glassCreations == glassBeforeDisplayChange + 1 && glass.Frame is { Visible: true, Opacity: 0 },
                "Opening with reduced motion reuses the prepared light glass");
            CheckPanel("Reduced-motion open after display preparation", primaryAnchor);
            StartEntrance(); AdvanceRegularFrames(50);
            CheckPanel("Reduced-motion open after display preparation, 50 ms into the entrance", primaryAnchor);
            Escape(); AdvanceRegularFrames(141);

            await InterruptPreparation(() => { primaryAnchor = primary; window.RefreshTaskbarAnchor(); }, () => Snapshot(notice: true));
            Check(window.IsVisible && window.ShowingAlert && !window.TaskbarPreparing && !window.TaskbarPanelOpen,
                "An alert arriving during preparation opens normally");
            StartEntrance(); AdvanceRegularFrames(201);
            window.AlertAction.RaiseEvent(new RoutedEventArgs(Button.ClickEvent)); AdvanceRegularFrames(141);

            await InterruptPreparation(() => { primaryAnchor = primary with { Dpi = primary.Dpi + 24 }; window.RefreshTaskbarAnchor(); },
                () => window.ApplyPreferences(preferences with { TaskbarMode = false }));
            Check(window.IsVisible && window.ShowsHiddenIsland && !window.TaskbarPreparing && window.TaskbarPreparations == 2,
                "Leaving Taskbar during preparation restores the island");
            primaryAnchor = primary;
            await InterruptPreparation(() => window.ApplyPreferences(preferences), window.StopPresentation);
            await Dispatcher.Yield(DispatcherPriority.SystemIdle);
            Check(!window.IsVisible && !NativeWindowBounds.IsShown(Handle()) && !window.TaskbarPreparing && window.TaskbarPreparations == 2,
                "Stopping presentation cancels the preparation and hides its window");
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
        internal int HideCount { get; private set; }
        public IntPtr WindowHandle => IntPtr.Zero;
        public event Action? DeviceRemoved { add { } remove { } }
        public void Apply(BackdropFrame frame) => Frame = frame;
        public void MakeBlack() { }
        public void Hide()
        {
            HideCount++;
            if (Frame != null) Frame = Frame with { Visible = false };
        }
        public void Dispose() { }
    }

    [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool GetWindowRect(IntPtr hwnd, out ScreenRectangle bounds);
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] private static extern IntPtr GetWindowLongPtr(IntPtr hwnd, int index);
    [DllImport("user32.dll")] private static extern int GetWindowRgn(IntPtr hwnd, IntPtr region);
    [DllImport("gdi32.dll")] private static extern IntPtr CreateRectRgn(int left, int top, int right, int bottom);
    [DllImport("gdi32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool PtInRegion(IntPtr region, int x, int y);
    [DllImport("gdi32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool DeleteObject(IntPtr value);
}
