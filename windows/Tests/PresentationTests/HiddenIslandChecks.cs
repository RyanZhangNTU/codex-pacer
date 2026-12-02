using System;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Automation.Provider;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Shapes;
using CodexPacer.Windows;

internal static class HiddenIslandChecks
{
    internal static async Task Run(string output)
    {
        await using var engine = new EngineClient();
        using var appearance = new AppearanceFixture();
        var clock = Stopwatch.StartNew();
        double advance = 0;
        var display = PresentationTestDisplay.Current;
        var scene = new Window { Width = 520, Height = 130,
            WindowStyle = WindowStyle.None, ResizeMode = ResizeMode.NoResize, ShowActivated = false, ShowInTaskbar = false, Topmost = true };
        // A competing topmost window exposes an underlay that slipped down the Z order.
        var cover = new Window { Width = scene.Width, Height = scene.Height,
            WindowStyle = WindowStyle.None, ShowActivated = false, ShowInTaskbar = false, Topmost = true };
        BackdropPresentationChecks.Surface? glass = null;
        var window = new IslandWindow(engine, true, false, screenGeometry: display == null ? null : () => display.Geometry,
            appearanceSource: appearance,
            backdropFactory: _ => glass = new(),
            presentationClock: () => clock.Elapsed.TotalSeconds + advance) { AllowClose = true };
        var prefs = new DesktopPreferences { DisplayMode = "notch", IslandAppearance = "classic", IslandExpandMode = "click" };
        var shell = (Border)window.FindName("Shell");
        var header = (Grid)window.FindName("Header");
        var fill = (Rectangle)window.FindName("HandleFill");
        var rim = (System.Windows.Shapes.Path)window.FindName("Rim");
        var button = (Button)window.FindName("HiddenAction");
        MotionFrame frame = default;
        window.FrameApplied += value => frame = value;
        System.Drawing.Point? originalPointer = display == null ? System.Windows.Forms.Cursor.Position : null;

        void Prefer(DesktopPreferences next) { prefs = next; window.ApplyPreferences(next); }
        void Hover(bool inside) => window.RaiseEvent(new MouseEventArgs(Mouse.PrimaryDevice, Environment.TickCount)
            { RoutedEvent = inside ? Mouse.MouseEnterEvent : Mouse.MouseLeaveEvent });
        bool Pointer(RoutedEvent route)
        {
            var e = new MouseButtonEventArgs(Mouse.PrimaryDevice, Environment.TickCount, MouseButton.Left) { RoutedEvent = route };
            button.RaiseEvent(e); return e.Handled;
        }
        Color Ink() => ((SolidColorBrush)fill.Fill).Color;
        void PlaceUnderlay()
        {
            var area = window.VisibleScreenBounds;
            area.Inflate(20, 20);
            if (display != null)
            {
                var bounds = display.Monitor.Bounds;
                area.Intersect(new Rect(new Point(bounds.Left, bounds.Top), new Point(bounds.Right, bounds.Bottom)));
            }
            var pixels = new MotionBounds(area.X, area.Y, area.Width, area.Height);
            NativeWindowBounds.ApplyPixels(cover, pixels);
            NativeWindowBounds.ApplyPixels(scene, pixels);
        }
        async Task Rest(bool hidden)
        {
            await window.WaitForPresentationAsync();
            Check(window.ShowsHiddenIsland == hidden && frame.Hidden == (hidden ? 1 : 0), "Expected a settled " + (hidden ? "line" : "bar"));
            if (display != null) TaskAlertChecks.CheckDisplayFrame(window, window.LogicalTarget, display);
        }
        var task = new EngineTask("task", "codex", null, null, null, "Synthetic task", "local", null, "running", "working", "",
            null, null, null, null, false, false, null, null, false, false, null, null);
        var ending = new EngineTaskRow("task", "codex", "Synthetic task", "Completed", null, null, null, "completed", "checkmark.circle",
            null, "", null, null, false, null, null, 0, true, false, false, null, false);
        var summary = new EngineHeader(0, null, new System.Collections.Generic.Dictionary<string, int>(), null, null, null, false);
        ulong sequence = 0;
        void Snapshot(EngineTask[]? tasks = null, EngineTaskRow[]? rows = null, EngineRequest[]? requests = null, int running = 0)
            => window.ReceiveSnapshot(new(1, "snapshot", ++sequence, true, sequence, tasks ?? [], requests ?? [], [], [], [], running, 0, null, false,
                new(rows ?? [], 3, 3, 1, summary, "0")));

        try
        {
            PresentationTestDisplay.ShowAtTopCenter(cover);
            PresentationTestDisplay.ShowAtTopCenter(scene);
            window.Owner = scene; Prefer(prefs); window.Show(); Snapshot();
            await Rest(false);
            var bar = window.LogicalTarget;
            if (originalPointer.HasValue)
            {
                var monitor = IslandScreen.Read(window, window.SelectedDisplay.Display);
                System.Windows.Forms.Cursor.Position = new((int)((monitor.Work.X + .84 * monitor.Work.Width) * monitor.Scale),
                    (int)((monitor.Work.Y + .5 * monitor.Work.Height) * monitor.Scale));
            }
            PlaceUnderlay();
            double barRadius = shell.CornerRadius.BottomLeft;
            Prefer(prefs with { IslandHideMode = "idle" }); await Rest(true);
            Snapshot([task], running: 1); await Rest(false);
            Snapshot([task with { Phase = "completed", Unread = true }], [ending]); await Rest(false);
            Snapshot(); await Rest(true); // The inbox deadline publishes the next snapshot.
            Snapshot([task with { Phase = "completed", ParentThreadId = "parent", Unread = true }], [ending with { Id = "parent", Unread = false }]);
            await Rest(true);
            Prefer(prefs with { IslandHideMode = "always" });
            Snapshot([task], running: 1); await Rest(true);
            foreach (string kind in new[] { "approval", "input" })
            {
                Snapshot(requests: [new("request", "codex", "task", kind, "Synthetic request", 1)]); await Rest(false);
                Snapshot(); await Rest(true);
            }
            Snapshot([task with { Phase = "waitingForInput" }]); await Rest(false);
            Snapshot(); await Rest(true);
            window.StripLeading.MinHeight = 144;
            foreach (var place in new IslandPlacement[] { new(IslandEdge.Top, .32, 0), new(IslandEdge.Bottom, .68, 1),
                new(IslandEdge.Left, 0, 0), new(IslandEdge.Left, 0, 1), new(IslandEdge.Right, 1, 0), new(IslandEdge.Right, 1, 1) })
                await CheckDock(place);
            // A free placement stays visible even when its coordinates touch an edge.
            Prefer(prefs with { IslandPlacement = new(IslandEdge.Free, .5, 0) }); await Rest(false);
            Prefer(prefs with { IslandPlacement = new(IslandEdge.Free, .5, .5) }); await Rest(false);
            var bridge = new NativeLayout(System.IO.Path.Combine(AppContext.BaseDirectory, "Engine"));
            Check(!bridge.CanHide(IslandEdge.Free) && bridge.HiddenFrame(window.LogicalTarget, IslandEdge.Free, false) == null &&
                bridge.HiddenFrame(window.LogicalTarget, IslandEdge.Free, true) == null, "A free bar has no resting or feedback line");
            Prefer(prefs with { IslandPlacement = null, Position = "bottomRight" }); await Rest(true);
            Prefer(prefs with { Position = "center" }); await Rest(false);
            Prefer(prefs with { DisplayMode = "notch", IslandHideMode = "never" }); await Rest(false);
            PlaceUnderlay();
            Prefer(prefs with { IslandHideMode = "always" }); await Rest(true);

            Color light = default;
            foreach (bool dark in new[] { false, true })
            {
                appearance.Set(appearance.Current with { Dark = dark });
                await Rest(true);
                string prefix = System.IO.Path.Combine(output, "hidden-island-" + (dark ? "dark-" : "light-"));
                var gray = Ink();
                if (!dark) light = gray;
                Check(gray.R == gray.G && gray.G == gray.B && (dark ? gray.R > light.R : gray.R is > 0 and < 180),
                    "The handle takes its gray from the system app theme");
                Check(frame.Drawing == new MotionBounds(bar.X + (bar.Width - 44) / 2, bar.Y, 44, 4.5)
                    && shell.ActualHeight == 4.5 && shell.ActualWidth == 44 && shell.CornerRadius == new CornerRadius(2.25)
                    && header.Visibility == Visibility.Collapsed && fill.Opacity == 1 && rim.Opacity == 0, "The resting line keeps its exact frame and corners");
                Check(Capture(window, shell, prefix + "line.png") == gray, "The line paints its system gray at full opacity");

                var center = shell.PointToScreen(new Point(22, 2));
                var lineHit = At(center);
                var besideHit = At(shell.PointToScreen(new Point(-6, 2)));
                var islandHandle = new WindowInteropHelper(window).Handle;
                var sceneHandle = new WindowInteropHelper(scene).Handle;
                Check(!ScreenNative.IsWindowVisible(window.DecorationWindowHandle), "The resting line hides its decoration window");
                Check(lineHit == islandHandle && besideHit == sceneHandle,
                    $"The line takes the click and the adjacent desktop belongs to the window underneath (line={lineHit:X}, beside={besideHit:X}, island={islandHandle:X}, scene={sceneHandle:X}, decoration={window.DecorationWindowHandle:X}, cover={new WindowInteropHelper(cover).Handle:X})");
                Prefer(prefs with { IslandExpandMode = "hover" });
                Hover(true);
                Check(Pointer(Mouse.PreviewMouseDownEvent) && Pointer(Mouse.PreviewMouseUpEvent) && !window.IsExpandedForAutomation,
                    "The hover handle consumes both button events without opening");
                await PresentationWait.UntilAsync(() => frame.Feedback == 1, "The 120 ms feedback must reach its rest");
                Check(frame.Drawing == new MotionBounds(bar.X + (bar.Width - 52) / 2, bar.Y, 52, 6) && shell.CornerRadius == new CornerRadius(3)
                    && Ink().R == Math.Min(255, gray.R + 38) && !window.IsExpandedForAutomation, "Hover brightens the 52 by 6 capsule before dwell opens it");
                Check(Capture(window, shell, prefix + "feedback.png") == Ink(), "The feedback fill reaches the captured pixels");
                Hover(false); await Task.Delay(420); await Rest(true);
                Check(frame.Feedback == 0 && !window.IsExpandedForAutomation, "Leaving cancels the deadline and feedback");

                // Hold a displayed sample so a slow compositor cannot skip the crossover PNG.
                clock.Stop(); Prefer(prefs with { IslandHideMode = "never" }); advance += .035;
                await PresentationWait.UntilAsync(() => frame.HandleOpacity is > 0 and < 1, "The opening must display a material crossover");
                Check(Near(frame.HandleOpacity, 1 - (1 - frame.Hidden) / .30) && Near(header.Opacity, 1 - frame.Hidden)
                    && Near(fill.Opacity, frame.HandleOpacity) && Near(shell.Background.Opacity, 1 - frame.HandleOpacity)
                    && Near(rim.Opacity, 1 - frame.HandleOpacity) && Near(shell.CornerRadius.TopLeft, 2.25 * frame.Hidden)
                    && Near(shell.CornerRadius.BottomLeft, barRadius + (2.25 - barRadius) * frame.Hidden),
                    "The material, rim, header and handle use the Swift sample");
                Capture(window, shell, prefix + "growth.png");
                Prefer(prefs with { IslandAppearance = "liquidGlassLight" });
                Check(window.GlassVisible && glass?.Last is { } backdrop && Near(backdrop.Opacity, 1 - frame.HandleOpacity),
                    "The native glass follows the same material crossover");
                Prefer(prefs with { IslandAppearance = "classic" });
                clock.Start(); await Rest(false);
                Prefer(prefs with { IslandHideMode = "always" }); await Rest(true);
                var dwell = Stopwatch.StartNew(); Hover(true);
                await Task.Delay(220);
                Check(dwell.Elapsed.TotalSeconds >= .4 || !window.IsExpandedForAutomation, "Dwell cannot open before 400 ms");
                await PresentationWait.UntilAsync(() => window.IsExpandedForAutomation, "Dwell must expand after pointer entry");
                Check(dwell.Elapsed.TotalSeconds >= .4, "The opening waits for the 400 ms deadline");
                window.CollapseForAutomation(); await Rest(true);
            }

            var peer = UIElementAutomationPeer.CreatePeerForElement(window);
            var expand = (IExpandCollapseProvider)peer.GetPattern(PatternInterface.ExpandCollapse);
            IntPtr hwnd = new WindowInteropHelper(window).Handle;
            string name = UiText.For(false).Text("layout.collapsed");
            await Task.Run(() =>
            {
                var root = AutomationElement.FromHandle(hwnd);
                var action = root.FindAll(TreeScope.Children, Automation.ControlViewCondition).Cast<AutomationElement>().Single();
                Check(action.Current.ControlType == ControlType.Button && action.Current.Name == name &&
                    ((ExpandCollapsePattern)root.GetCurrentPattern(ExpandCollapsePattern.Pattern)).Current.ExpandCollapseState == ExpandCollapseState.Collapsed,
                    "UIA exposes just the named button below the collapsed window");
                ((InvokePattern)action.GetCurrentPattern(InvokePattern.Pattern)).Invoke();
            }).WaitAsync(PresentationWait.Limit);
            await PresentationWait.UntilAsync(() => window.IsExpandedForAutomation, "Invoke must open the hover handle");
            expand.Collapse(); await Rest(true);
            expand.Expand(); await window.WaitForPresentationAsync(); expand.Collapse(); await Rest(true);
            appearance.Set(appearance.Current with { HighContrast = true, Animations = false }); await Rest(true);
            Check(Ink() == appearance.Current.Colors.Text, "High contrast uses the full system text color");
            Prefer(prefs with { IslandExpandMode = "click" });
            Hover(true); await Task.Delay(420);
            Check(frame.Feedback == 0 && !window.IsExpandedForAutomation, "Click mode never highlights or dwells");
            clock.Stop();
            button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            var panel = window.LogicalTarget;
            Check(window.IsExpandedForAutomation && frame.Bounds == panel && frame.Header == 0 && frame.Content == 0,
                "One click opens the reduced-motion panel at its final size");
            advance += .075;
            await PresentationWait.UntilAsync(() => Near(frame.Header, .5), "Reduce Motion must render the 75 ms sample");
            Check(frame.Bounds == panel && Near(frame.Content, .5) && Near(header.Opacity, .5) && Near(window.Expanded.Opacity, .5),
                "Both content layers fade while the panel stays at its target");
            advance += .076; clock.Start(); await window.WaitForPresentationAsync();
            Check(frame.Header == 1 && frame.Content == 1, "The 150 ms fade finishes at full opacity");
        }
        finally
        {
            window.Close(); scene.Close(); cover.Close();
            if (originalPointer is { } original) System.Windows.Forms.Cursor.Position = original;
        }

        async Task CheckDock(IslandPlacement place)
        {
            Prefer(prefs with { DisplayMode = "floating", IslandPlacement = place, IslandHideMode = "never", IslandExpandMode = "click" });
            await Rest(false);
            var work = display?.Geometry.WorkArea ?? IslandScreen.Read(window, window.SelectedDisplay.Display).Work;
            var dock = window.LogicalTarget;
            var line = ExpectedLine(dock, place.Edge, false);
            var dockCorners = shell.CornerRadius;
            double ShoulderDepth() => place.Vertical ? window.DecorationRegions.Shoulders.Width : window.DecorationRegions.Shoulders.Height;
            double fullShoulder = ShoulderDepth();
            int anchor = window.DestinationAnchor;
            PlaceUnderlay();
            double gap = place.Edge switch
            {
                IslandEdge.Top => line.Y - work.Y, IslandEdge.Bottom => work.Y + work.Height - line.Y - line.Height,
                IslandEdge.Left => line.X - work.X, _ => work.X + work.Width - line.X - line.Width
            };
            Check(Math.Abs(gap) <= .5 && (place.Vertical || Math.Abs(line.X + line.Width / 2 - work.X - work.Width / 2) > 1),
                $"{place} must touch its work-area edge at the island's own position");
            Prefer(prefs with { IslandHideMode = "always" }); await Rest(true);
            Check(frame.Drawing == line && shell.RenderSize == new Size(line.Width, line.Height) && shell.CornerRadius == new CornerRadius(2.25)
                && button.RenderSize == shell.RenderSize && button.IsEnabled && !window.Strip.IsHitTestVisible
                && (!place.Vertical || window.Strip.Visibility == Visibility.Hidden && window.Strip.RenderSize == shell.RenderSize)
                && window.DestinationAnchor == anchor && !ScreenNative.IsWindowVisible(window.DecorationWindowHandle),
                $"{place} must leave only the rounded line and its button");
            var center = new Point(line.Width / 2, line.Height / 2);
            var action = UIElementAutomationPeer.CreatePeerForElement(window).GetChildren().Single();
            Check(action.GetAutomationControlType() == AutomationControlType.Button && action.GetName() == UiText.For(false).Text("layout.collapsed") &&
                shell.InputHitTest(center) is DependencyObject hit && (hit == button || button.IsAncestorOf(hit)),
                $"{place} exposes the line as the collapsed-island button to both pointer and automation");
            var inward = place.Edge switch
            {
                IslandEdge.Top => new Vector(0, 10), IslandEdge.Bottom => new Vector(0, -10),
                IslandEdge.Left => new Vector(10, 0), _ => new Vector(-10, 0)
            };
            ScreenNative.DwmFlush();
            Check(At(shell.PointToScreen(center)) == new WindowInteropHelper(window).Handle &&
                At(shell.PointToScreen(center + inward)) == new WindowInteropHelper(scene).Handle &&
                At(shell.PointToScreen(center + (place.Vertical ? new Vector(0, 28) : new Vector(28, 0)))) == new WindowInteropHelper(scene).Handle,
                $"{place} takes input on the line and passes it through beside both axes");
            if (place.Edge == IslandEdge.Top || place.Edge == IslandEdge.Left && place.Y == 0)
            {
                foreach (bool dark in new[] { false, true })
                {
                    appearance.Set(appearance.Current with { Dark = dark }); await Rest(true);
                    string edge = place.Vertical ? "left" : "top", theme = dark ? "dark" : "light";
                    Check(Capture(window, shell, System.IO.Path.Combine(output, $"hidden-docked-{edge}-{theme}.png")) == Ink(),
                        $"The {theme} {edge} line paints its system gray");
                }
            }
            Snapshot(requests: [new("request", "codex", "task", "approval", "Synthetic request", 1)]); await Rest(false);
            Check(window.LogicalTarget == dock && shell.CornerRadius == dockCorners, $"{place} must restore its full bar or strip for a request");
            Snapshot(); await Rest(true);

            Prefer(prefs with { IslandExpandMode = "hover" });
            var gray = Ink();
            var dwell = Stopwatch.StartNew();
            clock.Stop(); Hover(true);
            Check(Pointer(Mouse.PreviewMouseDownEvent) && Pointer(Mouse.PreviewMouseUpEvent) && !window.IsExpandedForAutomation,
                $"{place} consumes a hover-mode click");
            advance += .13;
            await PresentationWait.UntilAsync(() => frame.Feedback == 1, $"Expected feedback at {place}");
            var feedback = ExpectedLine(dock, place.Edge, true);
            Check(frame.Drawing == feedback && shell.RenderSize == new Size(feedback.Width, feedback.Height) &&
                shell.CornerRadius == new CornerRadius(3) && Ink().R == Math.Min(255, gray.R + 38) && !window.IsExpandedForAutomation,
                $"{place} must brighten and grow along the dock before opening");
            clock.Start();
            await Task.Delay(200);
            Check(dwell.Elapsed.TotalSeconds >= .4 || !window.IsExpandedForAutomation, $"{place} opened before the dwell deadline");
            await PresentationWait.UntilAsync(() => window.IsExpandedForAutomation, $"Dwell must open {place}");
            Check(dwell.Elapsed.TotalSeconds >= .4, $"{place} must wait for the 400 ms dwell");
            window.CollapseForAutomation(); await Rest(true);

            ((IInvokeProvider)action.GetPattern(PatternInterface.Invoke)).Invoke();
            await PresentationWait.UntilAsync(() => window.IsExpandedForAutomation, $"UIA Invoke must open the line at {place}");
            window.CollapseForAutomation(); await Rest(true);

            Prefer(prefs with { IslandExpandMode = "click" });
            using var spring = new NativeMotion(System.IO.Path.Combine(AppContext.BaseDirectory, "Engine"), line, MotionRest.Hidden, position: anchor);
            clock.Stop();
            button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Check(window.IsExpandedForAutomation && window.DestinationAnchor == anchor, $"One click opens {place} around its panel anchor");
            Check(!place.Vertical || window.Strip.IsVisible, $"{place} shows the strip as soon as the reveal starts");
            spring.RetargetTo(window.LogicalTarget, MotionRest.Panel, 0, position: anchor);
            var expected = spring.At(.035);
            advance += .035;
            await PresentationWait.UntilAsync(() => frame.HandleOpacity is > 0 and < 1, $"Expected mid-growth at {place}");
            double Corner(double start)
            {
                double panel = start == 0 ? 0 : start + (27 - start) * expected.Expansion;
                return panel + (2.25 - panel) * expected.Hidden;
            }
            var c = shell.CornerRadius;
            Check(fullShoulder > 0 && Math.Abs(ShoulderDepth() - fullShoulder * (1 - expected.Hidden)) < .01,
                $"{place} shoulders must grow with the shell");
            Check(Near(frame.Drawing.X, expected.Bounds.X) && Near(frame.Drawing.Y, expected.Bounds.Y) &&
                Near(frame.Drawing.Width, expected.Bounds.Width) && Near(frame.Drawing.Height, expected.Bounds.Height) &&
                Near(frame.AnchorXVelocity, expected.AnchorXVelocity) && Near(frame.AnchorYVelocity, expected.AnchorYVelocity) &&
                Near(c.TopLeft, Corner(dockCorners.TopLeft)) && Near(c.TopRight, Corner(dockCorners.TopRight)) &&
                Near(c.BottomLeft, Corner(dockCorners.BottomLeft)) && Near(c.BottomRight, Corner(dockCorners.BottomRight)) &&
                Near(fill.Opacity, expected.HandleOpacity) && Near(shell.Background.Opacity, 1 - expected.HandleOpacity),
                $"{place} must follow the shared spring for its moving anchor, corners and material");
            advance += 2; clock.Start(); await window.WaitForPresentationAsync();
            window.CollapseForAutomation(); await Rest(true);
        }
    }

    internal static MotionBounds ExpectedLine(MotionBounds bar, IslandEdge edge, bool feedback)
    {
        double length = feedback ? 52 : 44, thickness = feedback ? 6 : 4.5;
        double x = bar.X + (bar.Width - length) / 2, y = bar.Y + (bar.Height - length) / 2;
        return edge switch
        {
            IslandEdge.Top => new(x, bar.Y, length, thickness),
            IslandEdge.Bottom => new(x, bar.Y + bar.Height - thickness, length, thickness),
            IslandEdge.Left => new(bar.X, y, thickness, length),
            IslandEdge.Right => new(bar.X + bar.Width - thickness, y, thickness, length),
            _ => throw new ArgumentOutOfRangeException(nameof(edge))
        };
    }

    private static Color Capture(IslandWindow window, Border shell, string path)
    {
        var root = (FrameworkElement)window.Content;
        var size = new Size(shell.ActualWidth, shell.ActualHeight);
        var area = new Rect(shell.TranslatePoint(new Point(), root), size);
        var visual = new DrawingVisual();
        using (var dc = visual.RenderOpen())
            dc.DrawRectangle(new VisualBrush(root) { ViewboxUnits = BrushMappingMode.Absolute, Viewbox = area, Stretch = Stretch.Fill }, null, new Rect(size));
        var image = new RenderTargetBitmap((int)Math.Ceiling(size.Width * 2), (int)Math.Ceiling(size.Height * 2), 192, 192, PixelFormats.Pbgra32);
        image.Render(visual);
        var png = new PngBitmapEncoder(); png.Frames.Add(BitmapFrame.Create(image));
        using var file = File.Create(path); png.Save(file);
        byte[] pixel = new byte[4];
        image.CopyPixels(new Int32Rect(image.PixelWidth / 2, image.PixelHeight / 2, 1, 1), pixel, 4, 0);
        return Color.FromArgb(pixel[3], pixel[2], pixel[1], pixel[0]);
    }

    private static IntPtr At(Point p) => WindowFromPoint(new((int)Math.Round(p.X), (int)Math.Round(p.Y)));
    [DllImport("user32.dll")] private static extern IntPtr WindowFromPoint(System.Drawing.Point point);
    private static bool Near(double a, double b) => Math.Abs(a - b) < 1e-6;
    private static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
}
