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
            var english = await CheckDemoFlags("en");
            await CheckFollowPointer(engine, english["completed"]);
            await CheckWindow(engine, scene, directory, english, chinese: false, light: false, captureSamples: false);
            Console.WriteLine("PASS task alert interactions: deadlines, placement, notifications and conversation opening");
            foreach (bool chinese in new[] { false, true })
            {
                var samples = chinese ? await CheckDemoFlags("zh-Hans") : english;
                foreach (bool light in new[] { false, true })
                    await CheckWindow(engine, scene, directory, samples, chinese, light, captureSamples: true);
            }
            Check(Directory.GetFiles(directory, "*.png").Length == 56, "Seven samples each have an entering and landed capture in both languages and materials");
            await TaskAlertPlacementChecks.Run(engine, scene, directory, english["many"]);
        }
        finally
        {
            PacerPalette.ApplyTone(wasLight);
            if (pointer is { } original) System.Windows.Forms.Cursor.Position = original;
        }
    }

    private static async Task CheckFollowPointer(EngineClient engine, EngineSnapshot sample)
    {
        using var native = new WindowsDisplayTopology(action => Application.Current.Dispatcher.BeginInvoke(action));
        var display = PresentationTestDisplay.Current?.Monitor ?? native.Current.First(value => value.Primary);
        int middle = (display.Work.Left + display.Work.Right) / 2;
        var left = display with { DevicePath = "qa-left", Bounds = display.Bounds with { Right = middle },
            Work = display.Work with { Right = middle }, Primary = true };
        var right = display with { DevicePath = "qa-right", Bounds = display.Bounds with { Left = middle },
            Work = display.Work with { Left = middle }, Primary = false };
        int x = middle - 1;
        var island = new IslandWindow(engine, true, false, displayTopologyFactory: () => new MutableDisplayTopology(left, right))
        {
            IsHitTestVisible = false, ShowActivated = false, AllowClose = true, HoldsDemoAlert = true,
            ReadPointer = () => (x, display.Work.Top)
        };
        var prefs = new DesktopPreferences { DisplayMode = "floating", DisplaySelection = "followPointer", IslandAppearance = "graphite" };
        prefs = IslandScreenMemory.RememberCurrent(prefs with { IslandPlacement = new(IslandEdge.Bottom, .5, 1) },
            right.DevicePath, right.Name, DateTimeOffset.UnixEpoch) with { IslandPlacement = null };
        // Delay the session's acknowledgements until after the alert opens.
        var pending = new Queue<Func<DesktopPreferences, DesktopPreferences>>();
        island.SaveIslandPlacement = edit => { pending.Enqueue(edit); return Task.FromResult(PreferencesApplyResult.Applied); };
        try
        {
            island.ApplyPreferences(prefs); island.Show();
            await island.WaitForPresentationAsync();
            Check(island.SelectedDisplay.Display == left, "Follow Pointer starts on the left");
            x = middle;
            island.ReceiveSnapshot(sample);
            Check(island.ShowingAlert && island.SelectedDisplay.Display == right, "An alert samples the pointer before its first frame");
            x = middle - 1;
            island.FollowPointer();
            await island.WaitForPresentationAsync();
            Check(island.ShowingAlert && island.VisibleScreenBounds.Left >= middle - 2, "The alert stays on its opening display");
            Check(Math.Abs(island.VisibleScreenBounds.Bottom - right.Work.Bottom) <= 2, "The alert uses the remembered edge before the save completes");
            while (pending.TryDequeue(out var edit))
            {
                prefs = edit(prefs);
                island.ApplyPreferences(prefs);
                Check(Math.Abs(island.VisibleScreenBounds.Bottom - right.Work.Bottom) <= 2, "An earlier display's save keeps the alert in place");
            }
            island.ApplyPreferences(prefs with { IslandAlertPopups = false });
            await island.WaitForPresentationAsync();
            Check(!island.ShowingAlert && island.SelectedDisplay.Display == left, "Dismissing the alert catches up");
        }
        finally { island.Close(); }
    }

    private static async Task<Dictionary<string, EngineSnapshot>> CheckDemoFlags(string language)
    {
        var samples = new Dictionary<string, EngineSnapshot>();
        foreach (string sample in new[] { "completed", "interrupted", "approval", "many" })
        {
            await using var engine = new EngineClient();
            var arrival = new TaskCompletionSource<EngineSnapshot>(TaskCreationOptions.RunContinuationsAsynchronously);
            int presentations = 0;
            engine.Snapshot += frame =>
            {
                if (!frame.Notices.Any(n => n.Alert != null)) return;
                presentations++; arrival.TrySetResult(frame);
            };
            await engine.StartAsync(Path.Combine(AppContext.BaseDirectory, "Engine/PacerEngine.exe"), true, language, referenceFixture: true, demoAlert: sample);
            var snapshot = await arrival.Task.WaitAsync(PresentationWait.Limit);
            samples.Add(sample, snapshot);
            var items = snapshot.Notices.Select(n => n.Alert).OfType<EngineTaskAlert>().ToArray();
            string kind = sample == "approval" ? "waiting" : sample == "many" ? "completed" : sample;
            Check(items.Length == (sample == "many" ? 3 : 1) && items.All(i => i.Kind == kind), "The demo engine emits eligible " + sample + " notices");
            var lead = items.Single(i => i.InitialSummary != null);
            Check(lead.Date == items.Max(i => i.Date) && items.All(i => i.Layout == "centered"), "Core picks the newest arrival and the no-camera layout");
            Check(lead.InitialSummary!.Sum(g => g.Count) == items.Length - 1, "Other demo arrivals appear in the summary");
            Check(items.All(i => i.Columns.Select(c => c.Kind).SequenceEqual(new[] { "status", "model", "speed", "time" })),
                "The demo reports the model, settled speed and turn duration");
            if (kind == "waiting") Check(items.Single().Status == snapshot.Requests.Single().Label, "The demo carries the approval's own label");
            await engine.SendAsync("refresh");
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(presentations == 1, "Refreshing the demo does not replay the alert");
        }
        return samples;
    }

    private static async Task CheckWindow(EngineClient engine, ProtectedScene scene, string directory, Dictionary<string, EngineSnapshot> samples, bool chinese, bool light, bool captureSamples)
    {
        using var appearance = new AppearanceFixture();
        using var presence = new DisplayPresence(observe: false);
        var clock = Stopwatch.StartNew(); double advance = 0;
        var deadlines = new AlertClock();
        var bounds = SceneFrame(scene);
        var sceneScreen = bounds with { Y = bounds.Y + 50, Height = bounds.Height - 100 };
        var display = PresentationTestDisplay.Current;
        var (screen, work) = display?.Geometry ?? (sceneScreen, sceneScreen);
        string? opened = null;
        var island = new IslandWindow(engine, true, chinese, appearanceSource: appearance, presence: presence, screenGeometry: () => (screen, work),
            presentationClock: () => clock.Elapsed.TotalSeconds + advance, openConversation: (plan, row) =>
            { opened = row.Id; return Task.FromResult(plan.Context == "link-" + row.Id); })
            { AllowClose = true, HoldsDemoAlert = chinese && light, AlertDeadlineStarting = deadlines.Arm };
        var shell = island.Shell; var ui = UiText.For(chinese);
        if (display != null) shell.IsHitTestVisible = false; // Hover and click are routed explicitly below.
        var prefs = new DesktopPreferences { DisplayMode = "notch", IslandAppearance = light ? "liquidGlassLight" : "graphite",
            IslandHideMode = "always", IslandExpandMode = "click" };
        var target = new MotionBounds(screen.X + (screen.Width - 580) / 2, screen.Y, 580, 86);
        var palette = samples["completed"].AlertPalette ?? throw new InvalidOperationException("Missing Core palette");
        var tone = light ? palette.Light : palette.Dark;
        EngineNotice Notice(string kind, string id = "target")
        {
            var basis = samples[kind].Notices.Single(n => n.Alert != null);
            var data = basis.Alert! with { TaskId = id };
            return basis with { Id = Guid.NewGuid().ToString("N"), Alert = data };
        }
        MotionFrame frame = default;
        TimeSpan? delayOnLanding = null;
        bool armedBeforeLanding = false;
        island.FrameApplied += value =>
        {
            if (value.Alert.HasAlert && !value.Alert.DidLand && deadlines.Remaining.HasValue) armedBeforeLanding = true;
            if (value.Alert.DidLand && !frame.Alert.DidLand) delayOnLanding = deadlines.Remaining;
            frame = value;
        };
        string prefix = ui.Language + "-" + prefs.IslandAppearance + "-";
        ulong sequence = 0;
        void Snapshot(IReadOnlyList<EngineTaskRow> rows, IReadOnlyList<EngineNotice> notices, IReadOnlyList<EngineRequest>? requests = null,
            EngineNotice? selected = null, IReadOnlyList<EngineAlertGroup>? groups = null, string? announcement = null)
        {
            var header = requests is { Count: > 0 } ? Header with { Attention = requests[^1].Kind, CoreSymbol = "hand.raised" } : Header;
            var links = rows.Select(r => new EngineActivityLink(r.Id, r.Provider, "link-" + r.Id)).ToArray();
            island.ReceiveSnapshot(new(1, "snapshot", ++sequence, true, sequence, [], requests ?? [], [], [], notices,
                0, requests?.Count ?? 0, null, false, new(rows, 3, 3, Math.Max(1, (rows.Count + 2) / 3), header, rows.Count.ToString()), ActivityLinks: links,
                AlertPalette: palette, AlertTaskId: selected?.Alert?.TaskId, AlertNoticeId: selected?.Id,
                AlertSummary: groups, AlertAnnouncement: announcement));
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
                // Core clips the alert's shadow and glow at the work-area edges.
                var area = display.Monitor.Work;
                crop.Left = Math.Max(crop.Left, area.Left); crop.Right = Math.Min(crop.Right, area.Right);
                crop.Top = Math.Max(crop.Top, area.Top); crop.Bottom = Math.Min(crop.Bottom, area.Bottom);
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
                    bool waiting = sample is "approval" or "input" or "decision";
                    var source = samples.TryGetValue(sample, out var real) ? real : samples[waiting ? "approval" : "completed"];
                    var lead = source.Notices.Single(n => n.Alert?.InitialSummary != null);
                    var data = lead.Alert!;
                    var row = source.Presentation!.Rows.Single(r => r.Id == data.TaskId);
                    var notices = source.Notices;
                    var requests = source.Requests;
                    string status = ui.Text(waiting ? "attention." + sample : sample == "failed" ? "activity.failed" :
                        sample == "interrupted" ? "island_alert.interrupted" : "island_alert.completed");
                    if (real == null)
                    {
                        // Exercise sparse payloads, including an effort-less model and a status-only request.
                        EngineAlertColumn[] sparse = sample switch
                        {
                            "failed" => [new("status"), data.Columns.Single(c => c.Kind == "time")],
                            "decision" => [new("status"), data.Columns.Single(c => c.Kind == "model") with { Effort = null }],
                            _ => [new("status")]
                        };
                        string spoken = string.Join(", ", new[] { row.Title, data.Module, status }.Concat(sparse.Skip(1).Select(c => c.Text)));
                        data = data with { Kind = waiting ? "waiting" : "interrupted", Status = status, Columns = sparse,
                            Announcement = spoken, AlertAnnouncement = spoken };
                        notices = [lead with { Alert = data }];
                        if (waiting) requests = [source.Requests.Single() with { Kind = sample, Label = status }];
                    }
                    var groups = data.InitialSummary!;
                    var landing = IslandPlacementGeometry.Clamp(work, target with { Height = groups.Count == 0 ? 86 : 112 });
                    clock.Stop();
                    Snapshot(source.Presentation.Rows, notices, requests);
                    Check(island.ShowingAlert && Near(island.LogicalTarget, landing), "An attached alert targets the display's top center within the work area");
                    advance += .32;
                    await PresentationWait.UntilAsync(() => frame.Alert.HasAlert && frame.Alert.Reveal[2] is > 0 and < 1, "Expected a mid-entrance sample");
                    await Dispatcher.Yield(DispatcherPriority.ContextIdle);
                    Check(frame.Alert.Depth > 0 && frame.Alert.Glow is > 0 and <= .14 && island.DecorationWindowHandle != IntPtr.Zero,
                        "The landing glow and shadow use the bridge's depth sample");
                    DwmFlush(); Capture(sample + "-entering");
                    clock.Start(); await island.WaitForPresentationAsync();
                    Check(frame.Alert.DidLand && shell.ActualWidth == landing.Width && shell.ActualHeight == landing.Height,
                        "The landed frame includes the summary only when other tasks qualify");
                    if (display != null) CheckDisplayFrame(island, landing, display);
                    double radius = groups.Count == 0 ? 26 : 28;
                    Check(frame.Alert.Glow == 0 && frame.Alert.Depth == 1 && shell.CornerRadius == new CornerRadius(0, 0, radius, radius),
                        "The landed corners follow the Core height");
                    var view = View();
                    CheckContent(view, data, status, tone, light, ui);
                    Check(AutomationProperties.GetName(island.AlertAction) == data.AlertAnnouncement && !island.Header.IsEnabled && !island.Strip.IsEnabled,
                        "The whole alert owns input and carries the full Core announcement");
                    DwmFlush(); Capture(sample + "-landed");
                    if (sample == "many")
                    {
                        Snapshot(source.Presentation.Rows, [], selected: lead, groups: [], announcement: data.Announcement);
                        await island.WaitForPresentationAsync();
                        Check(View() == view && shell.ActualHeight == 86 && AutomationProperties.GetName(island.AlertAction) == data.Announcement,
                            "A live summary can clear without replacing the presentation");
                        Snapshot(source.Presentation.Rows, [], selected: lead, groups: groups, announcement: data.AlertAnnouncement);
                        await island.WaitForPresentationAsync();
                        Check(shell.ActualHeight == 112 && frame.Alert.Mark == 1, "The summary grows the frame while the status mark stays drawn");
                        CheckContent(view, data, status, tone, light, ui);
                    }
                    if (island.HoldsDemoAlert && sample == "completed")
                    {
                        await deadlines.Advance(5200);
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
                if (light)
                {
                    var notice = Notice("completed");
                    var wing = notice.Alert! with { Layout = "wings", NotchWidth = 180 };
                    Snapshot([Row], [notice with { Alert = wing }]);
                    await island.WaitForPresentationAsync();
                    var header = View().Children.OfType<Grid>().Single(g => g.Name == "AlertHeader");
                    Check(header.ColumnDefinitions[1].ActualWidth >= wing.NotchWidth &&
                        Descendants<TextBlock>(header).Select(t => t.Text).SequenceEqual(new[] { wing.Name, wing.Module }),
                        "A projected camera leaves room between the task and app wings");
                    Check(((SolidColorBrush)shell.Background).Color == Colors.Black
                        && Matches(((TextBlock)header.Children[0]).Foreground, palette.Dark.Primary), "A real camera forces the dark face and palette");
                    await Reset();
                }
                return;
            }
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
            Snapshot([Row], [new("child", "completed", "", ""), new("quota", "lowQuota", "", "")]);
            Check(!island.ShowingAlert, "Notices without an eligible Core alert stay quiet");
            prefs = prefs with { DisplayMode = "floating", IslandPlacement = new(IslandEdge.Free, .30, .16) };
            await Reset(); Snapshot([Row], []); await island.WaitForPresentationAsync();
            var home = island.LogicalTarget;
            target = IslandPlacementGeometry.Clamp(work, new(home.X + (home.Width - 580) / 2, home.Y + (home.Height - 86) / 2, 580, 86));
            clock.Stop(); Snapshot([Row], [Notice("completed")]);
            advance += .32;
            await PresentationWait.UntilAsync(() => frame.Alert.HasAlert && !frame.Alert.DidLand, "The alert must enter before it lands");
            await deadlines.Advance(5000);
            Check(island.ShowingAlert && deadlines.Remaining == null, "The entrance does not start the landed deadline");
            // Let one landed alert expire on the unmodified WPF interval.
            deadlines.UseWallClock = true;
            clock.Start();
            await island.WaitForPresentationAsync();
            Check(Near(island.LogicalTarget, target), "The floating alert grows around its bar");

            Check(!armedBeforeLanding && delayOnLanding == TimeSpan.FromSeconds(5), "The five-second deadline starts at the first landed frame");
            await PresentationWait.UntilAsync(() => !island.ShowingAlert, "A landed alert must expire without more snapshots");
            Check(Stopwatch.GetElapsedTime(deadlines.StartedAt).TotalSeconds >= 4.95, "The landed alert stays up for five seconds");
            deadlines.UseWallClock = false;
            await island.WaitForPresentationAsync();
            Snapshot([Row], [Notice("completed")]); await island.WaitForPresentationAsync();

            var other = Row with { Id = "second", Title = "Second" };
            var newer = Notice("interrupted", other.Id);
            Snapshot([Row, other], [newer]);
            Check(View().Alert == newer.Alert, "A newer arrival immediately replaces the leading task");
            var group = new EngineAlertGroup("completed", 1, ui.Text("island_alert.summary.completed").Replace("%ld", "1"));
            var activeView = View();
            Snapshot([Row, other], [], selected: newer, groups: [group], announcement: newer.Alert!.Announcement + ", " + group.Text);
            await island.WaitForPresentationAsync();
            Check(View() == activeView && shell.ActualHeight == 112 && Descendants<TextBlock>(activeView).Any(t => Drawn(t) == group.Text),
                "A quiet snapshot grows the same presentation from 86 to 112 and draws its group");
            var changed = group with { Count = 2, Text = ui.Text("island_alert.summary.completed").Replace("%ld", "2") };
            Snapshot([Row, other], [], selected: newer, groups: [changed], announcement: newer.Alert.Announcement + ", " + changed.Text);
            Check(Descendants<TextBlock>(activeView).Any(t => Drawn(t) == changed.Text), "A count change updates the existing summary");
            Snapshot([Row, other], [], selected: newer, groups: [], announcement: newer.Alert.Announcement);
            await island.WaitForPresentationAsync();
            Check(shell.ActualHeight == 86 && !Descendants<Border>(activeView).Any(b => b.Name == "AlertSummary"),
                "Clearing the groups restores the short frame");
            await deadlines.Advance(2000);
            Snapshot([Row, other], [Notice("completed")]);
            await deadlines.Advance(4000);
            Check(island.ShowingAlert, "A landed replacement gets a fresh five seconds");
            Snapshot([Row, other], [Notice("completed")]);
            Check(View().Alert.TaskId == Row.Id, "The last arrival supplies the conversation");
            await deadlines.Advance(4999);
            Check(island.ShowingAlert, "A replacement keeps five seconds after landing");
            await deadlines.Advance(1);
            Check(!island.ShowingAlert, "The replacement's five-second deadline must dismiss");
            await island.WaitForPresentationAsync();
            Check(island.LogicalTarget == home, "Retraction returns to the saved free placement");

            var rows = Enumerable.Range(0, 8).Select(i => Row with { Id = i.ToString(), Title = "Conversation " + i }).ToArray();
            Snapshot(rows, []);
            island.Reveal(); await island.WaitForPresentationAsync();
            island.NextPage.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            island.NextPage.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            await island.WaitForPresentationAsync();
            var ordinaryPanel = island.LogicalTarget;
            island.PreviousPage.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            island.PreviousPage.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            island.CollapseForAutomation(); await island.WaitForPresentationAsync();
            home = island.LogicalTarget;
            target = IslandPlacementGeometry.Clamp(work, new(home.X + (home.Width - 580) / 2, home.Y + (home.Height - 86) / 2, 580, 86));
            Snapshot(rows, [Notice("completed", "7")]); await island.WaitForPresentationAsync();
            Hover(true); Hover(false);
            await deadlines.Advance(1499);
            Check(island.ShowingAlert && !island.IsExpandedForAutomation, "Leaving cancels the dwell");
            await deadlines.Advance(1);
            Check(!island.ShowingAlert && !island.IsExpandedForAutomation, "Leaving arms the shorter dismissal");
            await island.WaitForPresentationAsync();
            Snapshot(rows, [Notice("completed", "7")]); await island.WaitForPresentationAsync();
            // Enter just before the landed deadline. The dwell crosses it while the pointer stays inside.
            var dwellPoint = shell.PointToScreen(new Point(shell.ActualWidth / 2, 2));
            await deadlines.Advance(4750);
            if (!PresentationInput.Background)
                System.Windows.Forms.Cursor.Position = new((int)Math.Round(dwellPoint.X), (int)Math.Round(dwellPoint.Y));
            Hover(true);
            await deadlines.Advance(399);
            Check(island.ShowingAlert && !island.IsExpandedForAutomation, "Hover crosses the landed deadline and waits for the 400 ms dwell");
            await deadlines.Advance(1);
            Check(island.IsExpandedForAutomation, "Dwell opens the panel");
            await island.WaitForPresentationAsync();
            Check(island.PageNumber.Text.StartsWith("3 /", StringComparison.Ordinal) && island.LogicalTarget == ordinaryPanel,
                "Dwell opens the task's page at the same frame as an ordinary Free Move expansion");
            if (display != null) CheckDisplayFrame(island, ordinaryPanel, display);
            var taskRow = Descendants<TaskRow>(island.TaskPages).Single(row => ((TaskRowState)row.DataContext).Value.Id == "7");
            var top = taskRow.TranslatePoint(new Point(), island.ExpandedScroll).Y;
            Check(top >= -.5 && top + taskRow.ActualHeight <= island.ExpandedScroll.ActualHeight + .5, "The selected row is in view");
            Check(!island.VisibleScreenBounds.Contains(dwellPoint) &&
                island.InputHitTest(island.PointFromScreen(dwellPoint)) == island.AlertHoverArea,
                "The top of the alert remains a hover target above the open panel");
            var dwellPixel = new ScreenNative.Point { X = (int)Math.Round(dwellPoint.X), Y = (int)Math.Round(dwellPoint.Y) };
            var islandHandle = new WindowInteropHelper(island).Handle;
            await PresentationWait.UntilAsync(() => ScreenNative.WindowFromPoint(dwellPixel) == islandHandle,
                "Windows must still deliver pointer input at the dwell point");
            Hover(false);
            if (PresentationInput.Background)
                island.AlertHoverArea.RaiseEvent(new MouseEventArgs(Mouse.PrimaryDevice, Environment.TickCount) { RoutedEvent = Mouse.MouseEnterEvent });
            await Task.Delay(700);
            Check(island.IsExpandedForAutomation, "A stationary pointer holds the panel past its collapse deadline");
            if (PresentationInput.Background)
                island.AlertHoverArea.RaiseEvent(new MouseEventArgs(Mouse.PrimaryDevice, Environment.TickCount) { RoutedEvent = Mouse.MouseLeaveEvent });
            else
                System.Windows.Forms.Cursor.Position = new(scene.Bounds.Left + 2, scene.Bounds.Bottom - 2);
            await PresentationWait.UntilAsync(() => !island.IsExpandedForAutomation, "Leaving the old alert and the panel must collapse the island");
            await island.WaitForPresentationAsync();
            Check(island.LogicalTarget == home, "Closing the alert's panel restores Free Move");

            appearance.Set(appearance.Current with { Animations = false });
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            var hwnd = new WindowInteropHelper(island).Handle;
            var subscription = await engine.QueryAsync<AlertSubscription>("listenForAlertNotifications", new { window = hwnd.ToInt64() });
            if (display != null) Check(subscription == new AlertSubscription(display.Monitor.DeviceName, display.Monitor.DeviceName),
                $"The UIA listener and its island must use {display.Monitor.DeviceName}. Observed {subscription}.");
            var firstNotice = Notice("completed", "7");
            clock.Stop(); Snapshot(rows, [firstNotice]); advance += .075;
            await PresentationWait.UntilAsync(() => frame.Alert.Reduced && frame.Alert.Reveal[2] is > .45 and < .55, "Reduced motion fades for 150 ms");
            Check(Near(frame.Bounds, target) && frame.Alert.Glow == 0 && frame.Alert.HaloOpacity == 0 && frame.Alert.Wave == 0 && frame.Alert.Blur == default,
                "Reduced motion jumps to the final geometry without blur or decoration motion");
            advance += .076; clock.Start(); await island.WaitForPresentationAsync();
            var first = await engine.QueryAsync<AlertNotification>("nextAlertNotification", timeout: PresentationWait.Limit);
            var firstState = await engine.QueryAsync<JsonElement>("alertOpenRequests");
            Check(firstState.GetProperty("alertTask").GetString() == "7" && firstState.GetProperty("notifications").GetInt32() == 1 && first.Matches(AutomationProperties.GetName(island.AlertAction)),
                "The first presentation sends one UIA notification from the alert button with the full announcement");
            Snapshot(rows, [], selected: firstNotice, groups: [group], announcement: firstNotice.Alert!.Announcement + ", " + group.Text);
            Check(AutomationProperties.GetName(island.AlertAction).EndsWith(group.Text, StringComparison.Ordinal), "A live summary updates the UIA name");
            var replacementNotice = Notice("interrupted", "7");
            Snapshot(rows, [replacementNotice]);
            Snapshot(rows, [], selected: firstNotice, groups: [group], announcement: "Stale announcement");
            Check(AutomationProperties.GetName(island.AlertAction) == replacementNotice.Alert!.AlertAnnouncement,
                "An older update for the same task cannot overwrite its replacement");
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
            Check(calls.GetProperty("alertTask").ValueKind == JsonValueKind.Null && calls.GetProperty("prepared").GetString() == "link-7" && calls.GetProperty("completed").GetString() == "link-7",
                "The engine receives the selected row's prepare and complete requests");
            await island.WaitForPresentationAsync();
            Snapshot(rows, [Notice("completed", "2")]);
            island.AlertAction.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            await PresentationWait.UntilAsync(() => opened == "2" && !island.ShowingAlert, "Click opens the alert's row");
            var click = await engine.QueryAsync<JsonElement>("alertOpenRequests");
            Check(click.GetProperty("prepared").GetString() == "link-2", "The engine receives the clicked row's open request");
            await island.WaitForPresentationAsync();

            async Task DropWithNotices(bool replaceDuringSave, bool taskStillEligible)
            {
                var saved = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                island.SaveIslandPlacement = async edit =>
                {
                    await saved.Task.WaitAsync(PresentationWait.Limit);
                    prefs = edit(prefs); island.ApplyPreferences(prefs);
                    return PreferencesApplyResult.Applied;
                };
                var start = shell.PointToScreen(new Point(shell.ActualWidth / 2, shell.ActualHeight / 2));
                double x = prefs.IslandPlacement?.X < .5 ? .62 : .38;
                var inside = new Point(work.X + work.Width * x, work.Y + work.Height * .3);
                // Route screen coordinates through the drag without taking the desktop pointer.
                var drop = island.PointToScreen(new Point(inside.X - island.Left, inside.Y - island.Top));
                island.BeginMoveGesture(start, new Point(.5, .5), island.Header);
                Check(island.MovePointerTo(drop), "The synthetic drag must cross the move threshold");
                Snapshot(rows, [Notice("completed", "1")]);
                Snapshot(rows, [Notice("completed", "2")]);
                Check(!island.ShowingAlert, "Alerts wait while the bar is moving");
                var finish = island.FinishMoveAsync();
                Check(!finish.IsCompleted, "The placement save must still be pending");
                string newest = replaceDuringSave ? "3" : "2";
                if (replaceDuringSave) Snapshot(rows, [Notice("completed", newest)]);
                Snapshot(taskStillEligible ? rows : rows.Where(r => r.Id != newest).ToArray(), []);
                Check(!island.ShowingAlert, "Saving the placement still holds the newest arrival");
                saved.SetResult(); await finish.WaitAsync(PresentationWait.Limit);
                if (taskStillEligible)
                    await PresentationWait.UntilAsync(() => island.ShowingAlert, "The deferred alert must open after the save");
                await island.WaitForPresentationAsync();
                Check(island.ShowingAlert == taskStillEligible && (!taskStillEligible || View().Alert.TaskId == newest),
                    "The settled placement shows only the newest arrival whose task is still eligible");
                await Reset();
            }
            await DropWithNotices(replaceDuringSave: false, taskStillEligible: true);
            await DropWithNotices(replaceDuringSave: true, taskStillEligible: true);
            await DropWithNotices(replaceDuringSave: true, taskStillEligible: false);
            island.StopPresentation();
            Snapshot(rows, [Notice("completed", "2")]); Check(!island.ShowingAlert, "Stopped presentation stays quiet");
        }
        finally { island.Close(); }
    }

    // Keep the window's dispatcher timer armed, then deliver its real Tick when the test reaches its deadline.
    private sealed class AlertClock
    {
        private DispatcherTimer? timer;
        private TimeSpan now, due;
        internal TimeSpan? Remaining => timer?.IsEnabled == true ? due - now : null;
        internal bool UseWallClock { get; set; }
        internal long StartedAt { get; private set; }
        internal void Arm(DispatcherTimer deadline)
        {
            timer = deadline;
            due = now + deadline.Interval;
            if (UseWallClock) StartedAt = Stopwatch.GetTimestamp();
            else deadline.Interval = TimeSpan.FromDays(1);
        }
        internal async Task Advance(int milliseconds)
        {
            now += TimeSpan.FromMilliseconds(milliseconds);
            if (timer is not { IsEnabled: true } deadline || now < due) return;
            var tick = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            void Ticked(object? sender, EventArgs args) => tick.TrySetResult();
            deadline.Tick += Ticked;
            try
            {
                deadline.Interval = TimeSpan.Zero;
                await tick.Task.WaitAsync(PresentationWait.Limit);
            }
            finally { deadline.Tick -= Ticked; }
        }
    }

    private static string Drawn(TextBlock label) => label.Inlines.Count == 0 ? label.Text : string.Concat(label.Inlines.OfType<Run>().Select(run => run.Text));

    private static bool Matches(Brush brush, int rgb)
    {
        var color = ((SolidColorBrush)brush).Color;
        return (color.R << 16 | color.G << 8 | color.B) == rgb;
    }

    private static void CheckContent(TaskAlertView view, EngineTaskAlert data, string status, EngineAlertTone tone, bool light, UiText ui)
    {
        static Color ColorOf(Brush ink) => ((SolidColorBrush)ink).Color;
        var header = view.Children.OfType<Grid>().Single(g => g.Name == "AlertHeader");
        var labels = Descendants<TextBlock>(header).ToArray();
        Check(data.Layout == "centered" && Descendants<Image>(header).Single().Width == 20
            && labels.Select(t => t.Text).SequenceEqual(new[] { data.Module, "·", data.Name }), "The centered header draws the app, module, dot and task");
        Check(Matches(labels[0].Foreground, tone.Secondary) && Matches(labels[1].Foreground, tone.Quaternary)
            && Matches(labels[2].Foreground, tone.Primary), "Header ink matches the Core material palette");
        var columns = view.Children.OfType<Grid>().Single(g => g.Name == "AlertColumns");
        Check(columns.Children.Count == data.Columns.Count && columns.ColumnDefinitions.Count == data.Columns.Count, "Missing columns leave no empty cells");
        for (int i = 0; i < data.Columns.Count; i++)
        {
            var column = data.Columns[i];
            var cell = (Grid)columns.Children[i];
            var text = Descendants<TextBlock>(cell).ToArray();
            if (i > 0)
            {
                var rule = cell.Children.OfType<Border>().Single();
                Check(Matches(rule.Background, tone.ColumnRule.Rgb) && rule.Opacity == tone.ColumnRule.Opacity, "The column divider uses the Core rule");
            }
            switch (column.Kind)
            {
                case "status":
                    Check(text.Single().Text == status && text[0].FontSize == 16 && Matches(text[0].Foreground, tone.Tints[data.Kind])
                        && ColorOf(text[0].Foreground) == view.Tint, "Status and disc use the projected kind and status text");
                    break;
                case "model":
                    var model = text.Single(t => t.Text == column.Text);
                    Check(ColorOf(model.Foreground) == ColorOf(PacerPalette.ProviderShade(data.App, light)) && model.FontWeight == FontWeights.SemiBold
                        && (column.Effort == null ? text.Length == 1 : text.Any(t => t.Text == column.Effort && t.Opacity == .62)),
                        "The model and optional effort use the provider shade");
                    break;
                default:
                    var metric = text.Single();
                    Check(Drawn(metric) == column.Text + (column.Kind == "speed" ? " t/s" : "") && Matches(metric.Foreground, tone.Tertiary)
                        && metric.Inlines.OfType<Run>().Any(r => r.FontSize == 22 && Matches(r.Foreground, tone.Primary)),
                        "The formatted reading preserves its digits and units");
                    break;
            }
        }
        Check(!Descendants<Button>(view).Any(), "The alert has no separate action button");
        var summary = view.Children.OfType<Border>().SingleOrDefault(b => b.Name == "AlertSummary");
        if (data.InitialSummary is { Count: > 0 } groups)
        {
            Check(summary != null && Matches(summary.BorderBrush, tone.SummaryRule.Rgb) && summary.BorderBrush.Opacity == tone.SummaryRule.Opacity
                && Descendants<TextBlock>(summary).Select(Drawn).SequenceEqual(new[] { ui.Text("island_alert.summary.also") }.Concat(groups.Select(g => g.Text))),
                "The summary draws the Core groups and top rule");
        }
        else Check(summary == null, "There is no summary row for a lone task");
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
    internal static void CheckDisplayFrame(IslandWindow island, MotionBounds expected, PresentationTestDisplay display)
    {
        var actual = island.VisibleScreenBounds;
        double scale = display.Scale;
        var pixels = new Rect(expected.X * scale, expected.Y * scale, expected.Width * scale, expected.Height * scale);
        Check(Math.Abs(actual.Left - pixels.Left) <= scale && Math.Abs(actual.Top - pixels.Top) <= scale &&
            Math.Abs(actual.Right - pixels.Right) <= scale && Math.Abs(actual.Bottom - pixels.Bottom) <= scale,
            $"Expected the island at {pixels} on {display.Monitor.DeviceName}, found {actual}.");
    }

    internal static bool Near(MotionBounds a, MotionBounds b) => Math.Abs(a.X - b.X) < .001 && Math.Abs(a.Y - b.Y) < .001 &&
        Math.Abs(a.Width - b.Width) < .001 && Math.Abs(a.Height - b.Height) < .001;

    internal static MotionBounds SceneFrame(ProtectedScene scene)
    {
        var bounds = scene.Bounds;
        double scale = PresentationTestDisplay.Current?.Scale ?? GetDpiForWindow(scene.Handle) / 96.0;
        return new(bounds.Left / scale, bounds.Top / scale, bounds.Width / scale, bounds.Height / scale);
    }
    [DllImport("user32.dll")] private static extern uint GetDpiForWindow(IntPtr hwnd);
    [DllImport("dwmapi.dll")] private static extern int DwmFlush();
    internal static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
}
