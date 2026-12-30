using System;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using CodexPacer.Windows;
using static TaskAlertChecks;

internal static class TaskAlertPlacementChecks
{
    private sealed record Example(IslandPlacement Place, int Anchor, FlatSides Flat, string Rim, string? Capture = null);

    private static readonly Example[] Examples =
    [
        new(new(IslandEdge.Top, .34, 0), 0, FlatSides.Top, "blr", "top-dock"),
        new(new(IslandEdge.Top, .66, 0), 0, FlatSides.Top, "blr"),
        new(new(IslandEdge.Bottom, .55, 1), 5, FlatSides.Bottom, "tlr", "bottom-dock"),
        new(new(IslandEdge.Left, 0, 0), 1, FlatSides.Left, "tbr"),
        new(new(IslandEdge.Left, 0, 1), 2, FlatSides.Left, "tbr", "strip"),
        new(new(IslandEdge.Right, 1, 0), 3, FlatSides.Right, "tbl"),
        new(new(IslandEdge.Right, 1, 1), 4, FlatSides.Right, "tbl"),
        new(new(IslandEdge.Free, .45, .52), 0, FlatSides.None, "tblr", "floating"),
        new(new(IslandEdge.Free, 0, .54), 0, FlatSides.None, "tblr"),
        new(new(IslandEdge.Free, 1, .54), 0, FlatSides.None, "tblr"),
        new(new(IslandEdge.Free, .54, 0), 0, FlatSides.None, "tblr"),
        new(new(IslandEdge.Free, .54, 1), 0, FlatSides.None, "tblr")
    ];

    internal static async Task Run(EngineClient engine, ProtectedScene scene, string directory, EngineSnapshot many)
    {
        using var appearance = new AppearanceFixture();
        using var presence = new DisplayPresence(observe: false);
        var clock = Stopwatch.StartNew();
        double advance = 0;
        var display = PresentationTestDisplay.Current;
        var sceneFrame = SceneFrame(scene);
        var (screen, work) = display?.Geometry ?? (sceneFrame, sceneFrame);
        var island = new IslandWindow(engine, true, false, appearanceSource: appearance, presence: presence,
            screenGeometry: () => (screen, work), presentationClock: () => clock.Elapsed.TotalSeconds + advance)
            { AllowClose = true, HoldsDemoAlert = true };
        MotionFrame sample = default;
        island.FrameApplied += next => sample = next;
        string library = Path.Combine(AppContext.BaseDirectory, "Engine");
        var bridge = new NativeLayout(library);
        try
        {
            if (display != null) island.Shell.IsHitTestVisible = false;
            island.Show();
            if (display == null)
            {
                var monitor = IslandScreen.Read(island, island.SelectedDisplay.Display);
                (screen, work) = (monitor.Screen, monitor.Work);
            }
            // Reserve a taskbar margin on the island's display and keep each capture inside the synthetic scene.
            var sceneBounds = scene.Bounds;
            var safe = Rect.Intersect(AsRect(work), AsRect(sceneFrame));
            safe.Inflate(-48, -56);
            work = new(Math.Ceiling(safe.Left), Math.Ceiling(safe.Top), Math.Floor(safe.Right) - Math.Ceiling(safe.Left),
                Math.Floor(safe.Bottom) - Math.Ceiling(safe.Top));
            // Pin the measured lane to the tall-strip regression regardless of the demo's current compact components.
            island.StripLeading.MinHeight = 160;
            island.ReceiveSnapshot(many with { Notices = [] });
            island.Reveal(); await island.WaitForPresentationAsync();
            island.CollapseForAutomation(); await island.WaitForPresentationAsync();

            foreach (string material in new[] { "liquidGlass", "liquidGlassLight" })
            {
                scene.Theme(material == "liquidGlass");
                foreach (var example in Examples.Where(e => material == "liquidGlass" || e.Capture != null))
                {
                    var prefs = new DesktopPreferences { DisplayMode = "floating", IslandPlacement = example.Place,
                        IslandAppearance = material, IslandExpandMode = "click" };
                    island.ApplyPreferences(prefs); await island.WaitForPresentationAsync();
                    var bar = island.LogicalTarget;
                    int islandAnchor = island.DestinationAnchor;
                    using var reference = new NativeMotion(library, bar, position: islandAnchor);
                    var placed = bridge.PlaceAlert(screen, work, false, bar, example.Place.Edge, islandAnchor,
                        reference.AlertWidth, reference.AlertSummaryHeight);
                    var expected = ExpectedFrame(bar, work, example, reference.AlertWidth, reference.AlertSummaryHeight);
                    void Check(bool condition, string message)
                    {
                        if (!condition) throw new InvalidOperationException($"{material}, {example.Place}, bar {bar}: {message}");
                    }
                    Check(placed == new AlertPlacement(expected, example.Anchor, example.Flat, false) &&
                        AsRect(work).Contains(AsRect(placed.Frame)), $"unexpected Core placement {placed}, expected {expected}");

                    clock.Stop();
                    island.ReceiveSnapshot(many);
                    Check(island.ShowingAlert && island.LogicalTarget == placed.Frame && island.DestinationAnchor == placed.Anchor,
                        "WPF must enter at the bridge frame and anchor");
                    reference.RetargetTo(placed.Frame, MotionRest.Alert, 0, position: placed.Anchor);
                    advance += .14;
                    await PresentationWait.UntilAsync(() => sample.Alert.Shape is > 0 and < 1, "Expected an entering alert");
                    var entering = reference.At(.14);
                    Check(Near(sample.Bounds, IslandPlacementGeometry.Clamp(work, entering.Bounds)) &&
                        Math.Abs(sample.AnchorXVelocity - entering.AnchorXVelocity) < .001 &&
                        Math.Abs(sample.AnchorYVelocity - entering.AnchorYVelocity) < .001, "the entering spring left its Core anchor");
                    advance += 2;
                    await island.WaitForPresentationAsync();
                    var shell = island.Shell;
                    Check(Near(sample.Drawing, expected) && Near(island.SurfaceBounds, expected) && shell.ActualWidth == expected.Width &&
                        shell.ActualHeight == expected.Height && island.AlertLayers.RenderSize == shell.RenderSize,
                        "the shell, container and alert canvas must fit the landed alert");
                    if (display != null) CheckDisplayFrame(island, expected, display);
                    CheckDecorationRegion(island, alert: true);
                    if (example.Place.Vertical)
                    {
                        var header = island.AlertLayers.Children.OfType<TaskAlertView>().Single().Children.OfType<Grid>().Single(g => g.Name == "AlertHeader");
                        Check(bar.Height > expected.Height && Math.Abs(header.TranslatePoint(new Point(), shell).Y) < .01 &&
                            island.Strip.ActualHeight == expected.Height, "the taller strip must yield the first row and both corners to the alert");
                    }
                    double r = reference.AlertRadius(expected.Height);
                    var corners = example.Flat switch
                    {
                        FlatSides.Top => new CornerRadius(0, 0, r, r), FlatSides.Bottom => new CornerRadius(r, r, 0, 0),
                        FlatSides.Left => new CornerRadius(0, r, r, 0), FlatSides.Right => new CornerRadius(r, 0, 0, r),
                        _ => new CornerRadius(r)
                    };
                    Check(shell.CornerRadius == corners && island.RimSides == example.Rim, "the corners and rim must follow Core's flat sides");
                    var pen = new Pen(Brushes.Black, 4);
                    foreach (var (side, point) in new[] { ('t', new Point(expected.Width / 2, 1)), ('b', new Point(expected.Width / 2, expected.Height - 1)),
                        ('l', new Point(1, expected.Height / 2)), ('r', new Point(expected.Width - 1, expected.Height / 2)) })
                        Check(island.Rim.Data.StrokeContains(pen, point) == example.Rim.Contains(side), $"incorrect rim stroke on side {side}");
                    var depth = island.DecorationRegions.Shadow;
                    Check(!depth.IsEmpty && AsRect(work).Contains(depth) && (example.Flat switch
                    {
                        FlatSides.Top => depth.Top == expected.Y, FlatSides.Bottom => depth.Bottom == expected.Y + expected.Height,
                        FlatSides.Left => depth.Left == expected.X, FlatSides.Right => depth.Right == expected.X + expected.Width,
                        _ => true
                    }), "the shadow and glow clip crosses the dock or work area");
                    if (example.Capture != null)
                    {
                        Check(island.GlassVisible, $"the {material} capture needs a visible glass underlay");
                        ScreenNative.DwmFlush();
                        var actual = island.VisibleScreenBounds;
                        double scale = display?.Scale ?? 1;
                        var crop = new ScreenNative.Bounds { Left = Math.Max(sceneBounds.Left, (int)Math.Floor(actual.Left - 40 * scale)),
                            Top = Math.Max(sceneBounds.Top, (int)Math.Floor(actual.Top - 40 * scale)),
                            Right = Math.Min(sceneBounds.Right, (int)Math.Ceiling(actual.Right + 40 * scale)),
                            Bottom = Math.Min(sceneBounds.Bottom, (int)Math.Ceiling(actual.Bottom + 48 * scale)) };
                        scene.Capture(Path.Combine(directory, $"{material}-{example.Capture}.png"), crop, ProtectedScene.Surfaces(island));
                    }
                    reference.At(2);
                    reference.RetargetTo(bar, MotionRest.Bar, 2, position: islandAnchor);
                    island.ApplyPreferences(prefs with { IslandAlertPopups = false });
                    advance += .11;
                    await PresentationWait.UntilAsync(() => sample.Alert.Shape is > 0 and < 1, "Expected a retracting alert");
                    Check(island.DestinationAnchor == islandAnchor && Near(sample.Bounds, reference.At(2.11).Bounds),
                        "the alert must fold back around the island's own anchor");
                    advance += 2; clock.Start();
                    await island.WaitForPresentationAsync();
                    Check(island.LogicalTarget == bar && Near(island.SurfaceBounds, bar) && shell.ActualHeight == bar.Height &&
                        (!example.Place.Vertical || island.Strip.ActualHeight == bar.Height), "retraction must restore the original bar or strip");
                    if (display != null) CheckDisplayFrame(island, bar, display);
                    if (example.Place.Edge == IslandEdge.Free) CheckDecorationRegion(island, alert: false);
                    if (material == "liquidGlass" && example.Place.Edge != IslandEdge.Free)
                    {
                        var hidden = prefs with { IslandHideMode = "always" };
                        var line = HiddenIslandChecks.ExpectedLine(bar, example.Place.Edge, false);
                        island.ApplyPreferences(hidden); await island.WaitForPresentationAsync();
                        Check(sample.Drawing == line, "the dock must settle into its line before the alert arrives");
                        if (display != null) CheckDisplayFrame(island, line, display);
                        clock.Stop();
                        island.ReceiveSnapshot(many);
                        Check(island.LogicalTarget == placed.Frame && island.DestinationAnchor == placed.Anchor,
                            "an alert from the line must use the full bar or strip as its origin");
                        advance += 2; await island.WaitForPresentationAsync();
                        if (display != null) CheckDisplayFrame(island, placed.Frame, display);
                        using var retract = new NativeMotion(library, placed.Frame, MotionRest.Alert, position: placed.Anchor);
                        retract.RetargetTo(line, MotionRest.Hidden, 0, position: islandAnchor);
                        island.ApplyPreferences(hidden with { IslandAlertPopups = false });
                        advance += .11;
                        await PresentationWait.UntilAsync(() => sample.Alert.Shape is > 0 and < 1, "Expected the alert to fold into the line");
                        Check(island.DestinationAnchor == islandAnchor && Near(sample.Bounds, IslandPlacementGeometry.Clamp(work, retract.At(.11).Bounds)),
                            "the alert and line must share the island's retraction spring");
                        advance += 2; clock.Start(); await island.WaitForPresentationAsync();
                        Check(island.ShowsHiddenIsland && sample.Drawing == line && shell.CornerRadius == new CornerRadius(2.25)
                            && !ScreenNative.IsWindowVisible(island.DecorationWindowHandle), "the outgoing alert must leave only the line");
                        if (display != null) CheckDisplayFrame(island, line, display);
                    }
                }
            }
            // Return to Top Center clears the dragged placement and leaves Free Move selected.
            island.ApplyPreferences(new DesktopPreferences { DisplayMode = "floating", Position = "center",
                IslandPlacement = null, PositionChosen = false, IslandExpandMode = "click" });
            await island.WaitForPresentationAsync();
            var centerBar = island.LogicalTarget;
            Check(Math.Abs(centerBar.Y - work.Y - 10) <= .5, "The recentered bar floats ten points below the work area");
            island.ReceiveSnapshot(many); await island.WaitForPresentationAsync();
            var floating = bridge.PlaceAlert(screen, work, false, centerBar, IslandEdge.Free, 0, 580, 112);
            double radius = island.Shell.CornerRadius.BottomRight;
            Check(island.ShowingAlert && Near(island.LogicalTarget, floating.Frame) && radius > 0 &&
                island.Shell.CornerRadius == new CornerRadius(radius) && island.RimSides == "tblr",
                "A recentered alert uses the floating frame, with four round corners and a complete rim");
        }
        finally { island.Close(); }
    }

    private static void CheckDecorationRegion(IslandWindow island, bool alert)
    {
        var window = island.DecorationWindowHandle;
        var bounds = ScreenNative.Read(window);
        var face = island.VisibleScreenBounds;
        var region = CreateRectRgn(0, 0, 0, 0);
        try
        {
            Check(region != IntPtr.Zero && ScreenNative.IsWindowVisible(window), "The decoration window must be visible");
            int kind = GetWindowRgn(window, region);
            if (!alert)
            {
                Check(kind == 0, "The floating bar must drop the alert region on retraction");
                return;
            }
            int x = (int)(face.Left + face.Width / 2 - bounds.Left);
            int y = (int)(face.Top + face.Height / 2 - bounds.Top);
            bool outside = PtInRegion(region, x, (int)(face.Bottom - bounds.Top) + 5)
                || PtInRegion(region, x, (int)(face.Top - bounds.Top) - 5);
            Check(kind > 1 && !PtInRegion(region, x, y) && outside,
                "The native decoration must leave the alert face uncovered and keep its shadow");
            // The face's smooth edge blends with the shadow, so the hard native edge stays just inside it.
            int left = (int)Math.Floor(face.Left - bounds.Left), right = (int)Math.Ceiling(face.Right - bounds.Left) - 1;
            int top = (int)Math.Floor(face.Top - bounds.Top), bottom = (int)Math.Ceiling(face.Bottom - bounds.Top) - 1;
            foreach (char side in island.RimSides)
            {
                var (startX, startY, stepX, stepY) = side switch
                { 't' => (x, top, 0, 1), 'b' => (x, bottom, 0, -1), 'l' => (left, y, 1, 0), _ => (right, y, -1, 0) };
                int covered = 0;
                while (covered < 8 && PtInRegion(region, startX + covered * stepX, startY + covered * stepY)) covered++;
                Check(covered is 1 or 2, $"The native decoration must stop one pixel inside side {side} of the face, not {covered}");
            }
        }
        finally { DeleteObject(region); }
    }

    [DllImport("gdi32.dll")] private static extern IntPtr CreateRectRgn(int left, int top, int right, int bottom);
    [DllImport("user32.dll")] private static extern int GetWindowRgn(IntPtr window, IntPtr region);
    [DllImport("gdi32.dll")] private static extern bool PtInRegion(IntPtr region, int x, int y);
    [DllImport("gdi32.dll")] private static extern bool DeleteObject(IntPtr region);

    private static MotionBounds ExpectedFrame(MotionBounds bar, MotionBounds work, Example example, double width, double height)
    {
        width = Math.Min(width, work.Width);
        height = Math.Min(height, work.Height);
        double x = example.Place.Edge switch
        {
            IslandEdge.Left => bar.X, IslandEdge.Right => bar.X + bar.Width - width, _ => bar.X + (bar.Width - width) / 2
        };
        double y = example.Place.Edge == IslandEdge.Free ? bar.Y + (bar.Height - height) / 2 :
            example.Anchor is 2 or 4 or 5 ? bar.Y + bar.Height - height : bar.Y;
        return new(Math.Clamp(x, work.X, work.X + work.Width - width), Math.Clamp(y, work.Y, work.Y + work.Height - height), width, height);
    }

    private static Rect AsRect(MotionBounds bounds) => new(bounds.X, bounds.Y, bounds.Width, bounds.Height);
}
