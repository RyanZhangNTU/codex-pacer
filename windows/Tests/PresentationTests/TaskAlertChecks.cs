using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;
using CodexPacer.Windows;

internal static class TaskAlertChecks
{
    private static readonly EngineHeader Header = new(0, null, new Dictionary<string, int>(), null, null, null, false);
    private static readonly EngineTaskRow Row = new("target", "codex", "Synthetic conversation", "", null, null, null,
        "completed", "checkmark.circle", null, "GPT-6.1", null, null, false, null, null, 0, true, false, false, null, false);
    private static EngineNotice Notice(string kind, string id = "target") =>
        new("notice-" + id, kind, "", "", TaskRowId: id, TurnTime: kind == "completed" ? "3m 12s" : null);

    internal static async Task Run(string output)
    {
        string directory = Path.Combine(output, "alerts", Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(directory);
        await using var engine = new EngineClient();
        await engine.StartAsync(Environment.ProcessPath!, true, "alert");
        await using var scene = await ProtectedScene.Start(directory);
        System.Drawing.Point? pointer = PresentationInput.Background ? null : System.Windows.Forms.Cursor.Position;
        bool wasLight = PacerPalette.Light;
        try
        {
            if (pointer.HasValue)
            {
                var bounds = scene.Bounds;
                System.Windows.Forms.Cursor.Position = new(bounds.Left + 2, bounds.Bottom - 2);
            }
            await CheckWindow(engine, scene, directory, chinese: false, light: false, captureSamples: false);
            Console.WriteLine("PASS task alert interactions: deadlines, placement, notifications and conversation opening");
            foreach (bool chinese in new[] { false, true })
                foreach (bool light in new[] { false, true })
                    await CheckWindow(engine, scene, directory, chinese, light, captureSamples: true);
            await CheckDemoFlags();
        }
        finally
        {
            PacerPalette.ApplyTone(wasLight);
            if (pointer is { } original) System.Windows.Forms.Cursor.Position = original;
        }
    }

    private static async Task CheckDemoFlags()
    {
        foreach (string sample in new[] { "completed", "interrupted", "approval", "many" })
        {
            await using var engine = new EngineClient();
            var arrival = new TaskCompletionSource<EngineSnapshot>(TaskCreationOptions.RunContinuationsAsynchronously);
            int presentations = 0;
            engine.Snapshot += frame =>
            {
                if (!frame.Notices.Any(n => n.TaskRowId != null)) return;
                presentations++; arrival.TrySetResult(frame);
            };
            await engine.StartAsync(Path.Combine(AppContext.BaseDirectory, "Engine/PacerEngine.exe"), true, "en", referenceFixture: true, demoAlert: sample);
            var snapshot = await arrival.Task.WaitAsync(PresentationWait.Limit);
            var items = snapshot.Notices.Select(n => TaskAlertItem.Resolve(n, snapshot, UiText.For(false))).OfType<TaskAlertItem>().ToArray();
            string kind = sample == "approval" ? "waiting" : sample == "many" ? "completed" : sample;
            Check(items.Length == (sample == "many" ? 3 : 1) && items.All(i => i.Kind == kind), "The demo engine emits eligible " + sample + " notices");
            if (kind == "completed") Check(items.All(i => i.Detail.Length > 0), "Demo completions carry the turn duration");
            if (kind == "waiting") Check(items.Single().Detail == snapshot.Requests.Single().Label, "The demo carries the approval's own label");
            await engine.SendAsync("refresh");
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(presentations == 1, "Refreshing the demo does not replay the alert");
        }
    }

    private static async Task CheckWindow(EngineClient engine, ProtectedScene scene, string directory, bool chinese, bool light, bool captureSamples)
    {
        using var appearance = new AppearanceFixture();
        using var presence = new DisplayPresence(observe: false);
        var clock = Stopwatch.StartNew(); double advance = 0;
        var bounds = scene.Bounds;
        double scale = GetDpiForWindow(scene.Handle) / 96.0;
        var sceneScreen = new MotionBounds(bounds.Left / scale, bounds.Top / scale + 50,
            bounds.Width / scale, bounds.Height / scale - 100);
        var display = PresentationTestDisplay.Current;
        var geometry = display?.Geometry ?? (Screen: sceneScreen, WorkArea: sceneScreen);
        string? opened = null;
        var island = new IslandWindow(engine, true, chinese, appearanceSource: appearance, presence: presence, screenGeometry: () => geometry,
            presentationClock: () => clock.Elapsed.TotalSeconds + advance, openConversation: (plan, row) =>
            { opened = row.Id; return Task.FromResult(plan.Context == "link-" + row.Id); }) { AllowClose = true, HoldsDemoAlert = chinese && light };
        var shell = island.Shell; var ui = UiText.For(chinese);
        if (display != null) shell.IsHitTestVisible = false; // Hover and click are routed explicitly below.
        var prefs = new DesktopPreferences { DisplayMode = "notch", IslandAppearance = light ? "liquidGlassLight" : "graphite",
            IslandHideMode = "always", IslandExpandMode = "click" };
        var screen = geometry.Screen;
        var target = new MotionBounds(screen.X + (screen.Width - 372) / 2, screen.Y, 372, 72);
        MotionFrame frame = default;
        long landedAt = 0;
        island.FrameApplied += value =>
        {
            if (value.Alert.DidLand && !frame.Alert.DidLand) landedAt = Stopwatch.GetTimestamp();
            frame = value;
        };
        string prefix = ui.Language + "-" + prefs.IslandAppearance + "-";
        ulong sequence = 0;
        void Snapshot(EngineTaskRow[] rows, EngineNotice[] notices, EngineRequest[]? requests = null, EngineTask[]? tasks = null)
        {
            var header = requests is { Length: > 0 } ? Header with { Attention = requests[^1].Kind, CoreSymbol = "hand.raised" } : Header;
            var links = rows.Select(r => new EngineActivityLink(r.Id, r.Provider, "link-" + r.Id)).ToArray();
            island.ReceiveSnapshot(new(1, "snapshot", ++sequence, true, sequence, tasks ?? [], requests ?? [], [], [], notices,
                0, requests?.Length ?? 0, null, false, new(rows, 3, 3, Math.Max(1, (rows.Length + 2) / 3), header, rows.Length.ToString()), ActivityLinks: links));
        }
        void Hover(bool inside) => shell.RaiseEvent(new MouseEventArgs(Mouse.PrimaryDevice, Environment.TickCount)
            { RoutedEvent = inside ? Mouse.MouseEnterEvent : Mouse.MouseLeaveEvent });
        void Off() => island.ApplyPreferences(prefs with { IslandAlertPopups = false });
        async Task Reset()
        {
            Off(); Snapshot([], []); island.ApplyPreferences(prefs);
            await island.WaitForPresentationAsync();
        }
        void Capture(string name)
        {
            var actual = island.VisibleScreenBounds;
            double paddingScale = display?.Scale ?? 1;
            var crop = new ScreenNative.Bounds { Left = (int)Math.Floor(actual.Left - 40 * paddingScale), Top = (int)Math.Floor(actual.Top - 4 * paddingScale),
                Right = (int)Math.Ceiling(actual.Right + 40 * paddingScale), Bottom = (int)Math.Ceiling(actual.Bottom + 52 * paddingScale) };
            if (display != null)
            {
                // Only the padding above the screen edge falls outside the capture.
                crop.Top = Math.Max(crop.Top, display.Monitor.Bounds.Top);
                var depth = ScreenNative.Read(island.DecorationWindowHandle);
                Check(ScreenNative.IsWindowVisible(island.DecorationWindowHandle) && depth.Rectangle.Contains(crop.Rectangle),
                    $"Alert decoration {depth.Rectangle} must cover the exterior shadow and glow in {crop.Rectangle}");
            }
            scene.Capture(Path.Combine(directory, prefix + name + ".png"), crop, ProtectedScene.Surfaces(island));
        }
        TaskAlertView View() => island.AlertLayers.Children.OfType<TaskAlertView>().Last();
        try
        {
            scene.Theme(!light);
            island.ApplyPreferences(prefs); island.Show(); Snapshot([], []);
            await island.WaitForPresentationAsync();
            if (captureSamples)
            {
                foreach (string sample in new[] { "completed", "interrupted", "failed", "approval", "input", "decision", "many" })
                {
                    bool waiting = sample is "approval" or "input" or "decision", failed = sample == "failed", many = sample == "many";
                    string kind = waiting ? "waiting" : failed ? "interrupted" : many ? "completed" : sample;
                    // A failed turn may arrive as a completed notice.
                    string wire = waiting ? "waitingForInput" : failed ? "completed" : kind;
                    var row = Row with { Title = ui.Text("demo.optimize"), Phase = wire, Failed = failed };
                    var notice = Notice(wire) with { RequestID = waiting ? "req" : null };
                    string status = ui.Text(waiting ? "attention." + sample : failed ? "activity.failed" : "island_alert." + kind);
                    EngineRequest[] requests = waiting ? [new("other", "codex", row.Id, "decision", "Other request", 1),
                        new("req", "codex", row.Id, sample, status, 2)] : [];
                    var older = row with { Id = "older", Title = ui.Text("demo.review_notes") };
                    clock.Stop();
                    Snapshot(many ? [older, row] : [row], many ? [notice with { AlertDate = 2 }, Notice(wire, older.Id) with { AlertDate = 1 }] : [notice], requests);
                    Check(island.ShowingAlert && island.LogicalTarget == target, "Every entrance targets the display's top center");
                    advance += .32;
                    await PresentationWait.UntilAsync(() => frame.Alert.HasAlert && frame.Alert.Reveal.Title is > 0 and < 1, "Expected a mid-entrance sample");
                    await Dispatcher.Yield(DispatcherPriority.ContextIdle);
                    Check(frame.Alert.Depth > 0 && frame.Alert.Glow is > 0 and <= .14 && island.DecorationWindowHandle != IntPtr.Zero,
                        "The landing glow and shadow use the bridge's depth sample");
                    DwmFlush(); Capture(sample + "-entering");
                    clock.Start(); await island.WaitForPresentationAsync();
                    Check(frame.Alert.DidLand && shell.ActualWidth == 372 && shell.ActualHeight == 72, "The alert lands at 372 by 72");
                    if (display != null)
                    {
                        var actual = island.VisibleScreenBounds;
                        var monitor = display.Monitor.Bounds;
                        double center = (monitor.Left + (double)monitor.Right) / 2;
                        Check(Math.Abs(actual.Top - monitor.Top) <= display.Scale && Math.Abs(actual.Left + actual.Width / 2 - center) <= display.Scale,
                            $"Landed alert {actual} must touch the top center of {display.Monitor.DeviceName} {monitor}");
                    }
                    Check(frame.Alert.Glow == 0 && frame.Alert.Depth == 1 && shell.CornerRadius == new CornerRadius(0, 0, 30, 30), "The landed corners meet the screen");
                    var view = View();
                    string expectedTitle = many ? ui.Text("island_alert.count.completed").Replace("%ld", "2") : row.Title;
                    string duration = ui.Text("island_alert.duration").Replace("%@", notice.TurnTime ?? "");
                    string detail = many ? row.Title + " · " + older.Title : kind == "completed" ? duration : "";
                    string subtitle = many ? detail : row.Model + (detail.Length == 0 ? "" : " · " + detail);
                    var grid = (Grid)view.Children[0];
                    var labels = ((StackPanel)grid.Children[1]).Children.OfType<TextBlock>().ToArray();
                    var trailing = grid.Children[2] as TextBlock;
                    // The subtitle is built from runs (the model in its provider color); read what they draw.
                    static string Drawn(TextBlock text) => text.Inlines.Count > 0 ? string.Concat(text.Inlines.OfType<Run>().Select(run => run.Text)) : text.Text;
                    Check(Drawn(labels[0]) == expectedTitle && Drawn(labels[1]) == subtitle && trailing?.Text == status && trailing.FontSize == 17,
                        "The title, model, duration and plain trailing text match " + sample
                        + $" (got \"{Drawn(labels[0])}\" / \"{Drawn(labels[1])}\" / \"{trailing?.Text}\", expected \"{expectedTitle}\" / \"{subtitle}\" / \"{status}\")");
                    var tint = (Color)ColorConverter.ConvertFromString(kind switch {
                        "completed" => light ? "#13906F" : "#5FD0B0", "interrupted" => light ? "#C2453A" : "#FF8A7A", _ => light ? "#B5690F" : "#F0B260" });
                    Check(((SolidColorBrush)trailing!.Foreground).Color == tint && view.Tint == tint, "Status ink follows the island material");
                    string announcement = string.Join(", ", new[] { expectedTitle, many ? "" : row.Model, detail, status }.Where(s => s.Length > 0));
                    Check(AutomationProperties.GetName(island.AlertAction) == announcement && !island.Header.IsEnabled && !island.Strip.IsEnabled,
                        "The alert owns input and announces the visible status once");
                    DwmFlush(); Capture(sample + "-landed");
                    if (island.HoldsDemoAlert && sample == "completed")
                    {
                        await Task.Delay(5200);
                        Check(island.ShowingAlert, "Demo hold keeps the landed alert up for capture");
                    }
                    if (waiting)
                    {
                        Off(); await island.WaitForPresentationAsync();
                        Check(!island.ShowsHiddenIsland && !frame.Alert.HasAlert && frame.Header == 1 && frame.Hidden == 0,
                            "A pending request restores the attention bar after dismissal");
                        Check(Descendants<Border>(island.Badge).Any(b => Equals(b.Background, PacerPalette.Attention)),
                            "The pending request shows its amber badge");
                    }
                    await Reset();
                }
                return;
            }
            var failedRow = Row with { Failed = true };
            Off(); Snapshot([Row], [Notice("completed")]);
            Check(!island.ShowingAlert, "Pop-ups off suppresses live notices");
            island.ApplyPreferences(prefs); island.Reveal(); Snapshot([Row], [Notice("completed")]);
            Check(!island.ShowingAlert, "An expanded panel suppresses live notices");
            island.CollapseForAutomation();
            island.SetUpdateInputSuspended(true); Snapshot([Row], [Notice("completed")]);
            Check(!island.ShowingAlert, "An update prompt suppresses alerts");
            island.SetUpdateInputSuspended(false);
            presence.ApplyDisplayState(0); Snapshot([Row], [Notice("completed")]);
            Check(!island.ShowingAlert, "A sleeping display suppresses alerts");
            presence.ApplyDisplayState(1);
            var child = new EngineTask("target", "codex", null, null, "parent", "", "", null, "completed", "", "",
                null, null, null, null, false, false, null, null, false, false, null, null);
            Snapshot([Row], [Notice("completed")], tasks: [child]);
            Snapshot([Row with { ParentID = "parent", ModeTag = "review" }], [Notice("completed")]);
            Snapshot([Row], [Notice("lowQuota"), Notice("completed") with { TaskRowId = null }]);
            Check(!island.ShowingAlert, "Child, delegated, quota and unresolved notices stay quiet");
            prefs = prefs with { DisplayMode = "floating", IslandPlacement = new(IslandEdge.Left, 0, .5) };
            await Reset(); var dock = island.LogicalTarget;
            Snapshot([Row], [Notice("completed")]); await island.WaitForPresentationAsync();
            Check(island.LogicalTarget == target && dock.Height > dock.Width, "The docked strip alerts at the top center");
            await Reset(); Check(island.LogicalTarget == dock, "The strip returns to its dock");
            prefs = prefs with { IslandPlacement = new(IslandEdge.Free, .25, .55) };
            await Reset(); var home = island.LogicalTarget;
            Snapshot([Row], [Notice("completed")]);
            await island.WaitForPresentationAsync();
            Check(island.LogicalTarget == target && home != target, "Free Move also alerts at the top center");

            // Time the initial deadline from the first landed frame, including the tail of the icon animation.
            await PresentationWait.UntilAsync(() => !island.ShowingAlert, "A landed alert must expire without more snapshots");
            Check(Stopwatch.GetElapsedTime(landedAt).TotalSeconds >= 4.95, "The five-second deadline starts at the first landed frame");
            await island.WaitForPresentationAsync();
            Snapshot([Row], [Notice("completed")]); await island.WaitForPresentationAsync();

            var other = Row with { Id = "second", Title = "Second" };
            Snapshot([Row, other], [Notice("interrupted", other.Id)]);
            Snapshot([failedRow, other], [Notice("completed")]);
            Check(View().Alert.Items.Count == 2 && View().Alert.Title == ui.Text("island_alert.count.interrupted").Replace("%ld", "2")
                && View().Alert.Detail == Row.Title + " · Second" && View().Alert.Trailing == ui.Text("island_alert.interrupted"),
                "Replacement moves the task to the end and uses its group's status");
            var elapsed = Stopwatch.StartNew();
            await Task.Delay(4000);
            Check(island.ShowingAlert, "A landed replacement gets a fresh five seconds");
            Snapshot([Row, other], [Notice("completed")]);
            Check(View().Alert.Title == ui.Text("island_alert.count.mixed").Replace("%ld", "2"), "Mixed kinds use the mixed count");
            elapsed.Restart();
            await PresentationWait.UntilAsync(() => !island.ShowingAlert, "The five-second deadline must dismiss");
            Check(elapsed.Elapsed.TotalSeconds >= 4.95, "A replacement keeps five seconds after landing");
            await island.WaitForPresentationAsync();
            Check(island.LogicalTarget == home, "Retraction returns to the saved free placement");

            var firstRequest = new EngineRequest("r1", Row.Provider, Row.Id, "input", ui.Text("attention.input"), 1);
            var secondRequest = firstRequest with { Id = "r2", ActivityId = other.Id, DetectedAt = 2 };
            Snapshot([Row, other], [Notice("waitingForInput") with { RequestID = "r1" }, Notice("waitingForInput", other.Id) with { RequestID = "r2" }],
                [firstRequest, secondRequest]);
            Check(View().Alert.Title == ui.Text("island_alert.count.waiting").Replace("%ld", "2") &&
                View().Alert.Trailing == ui.Text("island_alert.waiting"), "Several requests use the shared waiting group label");
            await Reset();

            var rows = Enumerable.Range(0, 8).Select(i => Row with { Id = i.ToString(), Title = "Conversation " + i }).ToArray();
            Snapshot(rows, [Notice("completed", "7")]); await island.WaitForPresentationAsync();
            Hover(true); await Task.Delay(150); Hover(false); elapsed.Restart();
            await PresentationWait.UntilAsync(() => !island.ShowingAlert, "Leaving cancels the dwell");
            Check(!island.IsExpandedForAutomation && elapsed.Elapsed.TotalSeconds >= 1.45, "Leaving arms the shorter dismissal");
            await island.WaitForPresentationAsync();
            Snapshot(rows, [Notice("completed", "7")]); await island.WaitForPresentationAsync();
            // Enter just before the landed deadline. The dwell crosses it while the pointer stays inside.
            var untilEntry = TimeSpan.FromSeconds(4.75) - Stopwatch.GetElapsedTime(landedAt);
            if (untilEntry > TimeSpan.Zero) await Task.Delay(untilEntry);
            Hover(true); elapsed.Restart();
            await PresentationWait.UntilAsync(() => island.IsExpandedForAutomation, "Dwell opens the panel");
            Check(elapsed.Elapsed.TotalSeconds >= .38, "Hover waits for the 400 ms dwell");
            await island.WaitForPresentationAsync();
            double panelTop = display == null ? target.Y : Math.Round(target.Y, MidpointRounding.AwayFromZero);
            Check(island.PageNumber.Text.StartsWith("3 /", StringComparison.Ordinal) && island.LogicalTarget.Y == panelTop &&
                Math.Abs(island.LogicalTarget.X + island.LogicalTarget.Width / 2 - (target.X + 186)) < 1,
                "Dwell opens the task's page at the attached top center");
            var taskRow = Descendants<TaskRow>(island.TaskPages).Single(row => ((TaskRowState)row.DataContext).Value.Id == "7");
            var top = taskRow.TranslatePoint(new Point(), island.ExpandedScroll).Y;
            Check(top >= -.5 && top + taskRow.ActualHeight <= island.ExpandedScroll.ActualHeight + .5, "The selected row is in view");
            island.CollapseForAutomation(); await island.WaitForPresentationAsync();
            Check(island.LogicalTarget == home, "Closing the alert's panel restores Free Move");

            appearance.Set(appearance.Current with { Animations = false });
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            var hwnd = new WindowInteropHelper(island).Handle;
            var subscription = await engine.QueryAsync<AlertSubscription>("listenForAlertNotifications", new { window = hwnd.ToInt64() });
            if (display != null) Check(subscription == new AlertSubscription(display.Monitor.DeviceName, display.Monitor.DeviceName),
                $"The UIA listener and its island must use {display.Monitor.DeviceName}. Observed {subscription}.");
            clock.Stop(); Snapshot(rows, [Notice("completed", "7")]); advance += .075;
            await PresentationWait.UntilAsync(() => frame.Alert.Reduced && frame.Alert.Reveal.Title is > .45 and < .55, "Reduced motion fades for 150 ms");
            Check(frame.Bounds == target && frame.Alert.Glow == 0 && frame.Alert.HaloOpacity == 0 && frame.Alert.Wave == 0 && frame.Alert.Blur == default,
                "Reduced motion jumps to the final geometry without blur or decoration motion");
            advance += .076; clock.Start(); await island.WaitForPresentationAsync();
            var first = await engine.QueryAsync<AlertNotification>("nextAlertNotification", timeout: PresentationWait.Limit);
            var firstState = await engine.QueryAsync<JsonElement>("alertOpenRequests");
            Check(firstState.GetProperty("notifications").GetInt32() == 1 && first.Matches(AutomationProperties.GetName(island.AlertAction)),
                "The first presentation sends one UIA notification from the alert button with the full announcement");
            Snapshot(rows, [Notice("interrupted", "7")]);
            var replacement = await engine.QueryAsync<AlertNotification>("nextAlertNotification", timeout: PresentationWait.Limit);
            string name = AutomationProperties.GetName(island.AlertAction);
            Check(replacement.Matches(name), "The alert button announces the replacement");
            await Task.Run(() =>
            {
                var root = AutomationElement.FromHandle(hwnd);
                var children = root.FindAll(TreeScope.Children, Automation.ControlViewCondition).Cast<AutomationElement>().ToArray();
                Check(children.Length == 1, "Expected the alert button alone. Found " + string.Join(", ", children.Select(child =>
                    $"{child.Current.ControlType.ProgrammaticName} ({child.Current.ClassName}, {child.Current.AutomationId}, HWND={child.Current.NativeWindowHandle:X})")));
                var button = children.Single();
                Check(button.Current.ControlType == ControlType.Button && button.Current.Name == name, "UIA exposes one named button");
                ((InvokePattern)button.GetCurrentPattern(InvokePattern.Pattern)).Invoke();
            }).WaitAsync(PresentationWait.Limit);
            await PresentationWait.UntilAsync(() => opened == "7" && !island.ShowingAlert, "Invoke opens the newest conversation");
            var calls = await engine.QueryAsync<JsonElement>("alertOpenRequests");
            Check(await engine.QueryAsync<int>("stopAlertNotifications") == 2, "The two presentations send exactly two UIA notifications");
            Check(calls.GetProperty("prepared").GetString() == "link-7" && calls.GetProperty("completed").GetString() == "link-7",
                "The engine receives the selected row's prepare and complete requests");
            await island.WaitForPresentationAsync();
            Snapshot(rows, [Notice("completed", "2")]);
            island.AlertAction.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            await PresentationWait.UntilAsync(() => opened == "2" && !island.ShowingAlert, "Click opens the alert's row");
            var click = await engine.QueryAsync<JsonElement>("alertOpenRequests");
            Check(click.GetProperty("prepared").GetString() == "link-2", "The engine receives the clicked row's open request");
            island.StopPresentation();
            Snapshot(rows, [Notice("completed", "2")]); Check(!island.ShowingAlert, "Stopped presentation stays quiet");
        }
        finally { island.Close(); }
    }

    private static IEnumerable<T> Descendants<T>(DependencyObject parent) where T : DependencyObject
    {
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(parent); ++i)
        {
            var child = VisualTreeHelper.GetChild(parent, i);
            if (child is T match) yield return match;
            foreach (var value in Descendants<T>(child)) yield return value;
        }
    }
    [DllImport("user32.dll")] private static extern uint GetDpiForWindow(IntPtr hwnd);
    [DllImport("dwmapi.dll")] private static extern int DwmFlush();
    private static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
}
