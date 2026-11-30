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
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using CodexPacer.Windows;
using Cursor = System.Windows.Forms.Cursor;
using Pixel = System.Drawing.Point;

internal static class TaskEndExpansionChecks
{
    internal static async Task Run(string output)
    {
        await using var engine = new EngineClient();
        var island = new IslandWindow(engine, true, false, animationOverride: false) { ShowActivated = false };
        var prefs = new DesktopPreferences { DisplayMode = "floating", IslandPositionPerDisplay = false,
            IslandPlacement = new(IslandEdge.Free, .5, .35), IslandAppearance = "classic", IslandExpandMode = "click",
            SystemNotifications = false, MinimalNotch = true };
        var cursor = Cursor.Position;
        ulong sequence = 0;
        EngineSnapshot Frame(int index = 0, string phase = "completed", bool notify = true, bool pending = false) =>
            Snapshot(++sequence, index, phase, notify, pending);
        async Task Render(EngineSnapshot value)
        {
            island.QueueSnapshot(value);
            await PresentationWait.UntilAsync(() => island.RenderedSequence == value.Sequence, "The queued frame must reach the island");
            await island.WaitForPresentationAsync();
        }
        async Task ExpectCollapsed(EngineSnapshot value, string reason)
        {
            await Render(value);
            Check(!island.IsExpandedForAutomation, reason);
        }
        async Task WaitForClose(Stopwatch clock)
        {
            await PresentationWait.UntilAsync(() => !island.IsExpandedForAutomation, "An untouched ending must close");
            Check(clock.Elapsed.TotalSeconds is >= 4.8 and <= 7,
                $"The dwell should last five seconds after the latest ending, measured {clock.Elapsed.TotalSeconds:F2}s");
            await island.WaitForPresentationAsync();
        }
        try
        {
            island.ApplyPreferences(prefs);
            island.Show();
            await ExpectCollapsed(Frame(notify: false), "A startup card by itself must stay quiet");
            var work = island.SelectedDisplay.Display!.Work;
            var away = new Pixel(work.Left + 10, work.Bottom - 15);
            Cursor.Position = away;
            var islandHandle = new WindowInteropHelper(island).Handle;
            await using var editor = await DisplayWindowChecks.Fixture.Start(ordinary: true);
            var editorRect = new ScreenRectangle(work.Left + 14, work.Bottom - 125, work.Left + 224, work.Bottom - 15);
            await editor.Bounds(editorRect);
            await editor.Send("editor");
            await editor.Send("activate");
            MinimalNotchChecks.Click(new(editorRect.Left + 30, editorRect.Top + 30), editor.Handle);
            await editor.Send("ordinary");
            Cursor.Position = away;
            await TypeMarker("1", "1");
            async Task TypeMarker(string key, string expected)
            {
                Check(GetForegroundWindow() == editor.Handle, "Only type into the owned foreground editor");
                System.Windows.Forms.SendKeys.SendWait(key);
                Check(await editor.EditorMatches(expected), "The original editor must retain its caret and receive " + expected);
            }

            var settingOff = Frame(0);
            island.ApplyPreferences(prefs with { ExpandOnTaskEnd = false });
            await ExpectCollapsed(settingOff, "Opt-out keeps endings in the collapsed island");
            island.ApplyPreferences(prefs);
            await ExpectCollapsed(Frame(0, "running") with { Notices = [new("quota", "lowQuota", "Quota", "Fixture")] },
                "An unrelated notice must not expand for a running task");
            var child = Frame(1);
            await ExpectCollapsed(child with { Tasks = child.Tasks.Select(task => task.Id == child.Notices[0].TaskRowId
                ? task with { ParentThreadId = "fixture-parent" } : task).ToArray(),
                Presentation = child.Presentation! with { Rows = child.Presentation.Rows.Where(row => row.Id != child.Notices[0].TaskRowId).ToArray() } },
                "A child without a visible root row must not open the island");

            var ending = Frame(4);
            // The redraw moves the completed task from page one to page two before the dispatcher paints either frame.
            island.QueueSnapshot(ending with { Presentation = ending.Presentation! with { Rows = ending.Presentation.Rows.Reverse().ToArray() } });
            await Render(ending with { Sequence = ++sequence, Notices = [] });
            Check(island.IsExpandedForAutomation && !island.IsMinimalNotch && Page() == "2 / 2",
                "A coalesced ending must open the minimal island on its matching row, with system notifications off");
            Check(Descendants(island).OfType<TaskRow>().Any(row => ((TaskRowState)row.DataContext).Value.Id == ending.Notices[0].TaskRowId),
                "The completed row must be in the visible page");
            await TypeMarker("2", "12");
            var surface = (FrameworkElement)island.FindName("Shell");
            var image = new RenderTargetBitmap((int)Math.Ceiling(surface.ActualWidth), (int)Math.Ceiling(surface.ActualHeight), 96, 96, PixelFormats.Pbgra32);
            image.Render(surface);
            var png = new PngBitmapEncoder(); png.Frames.Add(BitmapFrame.Create(image));
            using (var file = File.Create(Path.Combine(output, "task-end-expanded.png"))) png.Save(file);
            await Task.Delay(2600);
            var clock = Stopwatch.StartNew();
            var failed = Frame(0, "interrupted", pending: true);
            await Render(failed);
            await Task.Delay(2700);
            Check(island.IsExpandedForAutomation, "A second ending must keep the panel open past its first deadline");
            await Render(failed with { Sequence = ++sequence });
            await WaitForClose(clock);
            Check(!island.IsMinimalNotch, "A remaining input request takes priority over the line when the peek closes");
            await TypeMarker("3", "123");
            await ExpectCollapsed(failed with { Sequence = ++sequence }, "Replaying the same ending must not reopen the panel");
            await Render(Frame(notify: false));
            Check(island.IsMinimalNotch, "Clearing the final pending request returns to the selected line");
            Console.WriteLine($"PASS coalesced completion, page, five-second rolling dwell ({clock.Elapsed.TotalSeconds:F2}s), focus, opt-out, history and replay");

            await Render(Frame(2));
            Cursor.Position = PointOn("ExpandedScroll");
            await PresentationWait.UntilAsync(() => island.IsMouseOver, "The real pointer must enter the revealed panel");
            await Task.Delay(5250);
            Check(island.IsExpandedForAutomation, "Pointer entry keeps the panel open until the reader leaves");
            Cursor.Position = away;
            await PresentationWait.UntilAsync(() => !island.IsExpandedForAutomation, "Leaving an unpinned peek restores the compact island");
            await Render(Frame(1, "interrupted"));
            var pin = (Button)island.FindName("PinButton");
            Check(pin.IsVisible && island.IsExpandedForAutomation, "The interrupted task must expose the pin action");
            string pinLabel = AutomationProperties.GetName(pin);
            Cursor.Position = PointOn("PinButton");
            await PresentationWait.UntilAsync(() => pin.IsMouseOver, "The real pointer must reach the pin button");
            MinimalNotchChecks.Click(PointOn("PinButton"), islandHandle);
            await PresentationWait.UntilAsync(() => AutomationProperties.GetName(pin) != pinLabel, "The pin button must process the native click before exit");
            Cursor.Position = away;
            await Task.Delay(5250);
            Check(island.IsExpandedForAutomation, "A real pin click keeps the ending open beyond five seconds");
            string pinnedPage = Page();
            await Render(Frame(4));
            Check(Page() == pinnedPage, "A pinned panel stays on the page the reader chose");
            island.CollapseForAutomation();
            await island.WaitForPresentationAsync();
            Console.WriteLine("PASS real pointer takeover and leave, pin and page ownership");

            await using (var fullscreen = await DisplayWindowChecks.Fixture.Start())
            {
                await PresentationWait.UntilAsync(() => island.FullscreenSuppressed && !island.IsVisible, "Fullscreen must hide the island");
                await ExpectCollapsed(Frame(0), "Hidden fullscreen endings stay quiet");
                await fullscreen.Send("hide");
                await PresentationWait.UntilAsync(() => island.IsVisible, "Leaving fullscreen restores the bar");
                Check(!island.IsExpandedForAutomation, "Fullscreen exit must not replay the hidden ending");
            }
            await editor.Send("activate");
            await editor.Send("ordinary");
            var bounds = island.NormalCollapsedBounds;
            var overlap = new ScreenRectangle(bounds.Left - 10, bounds.Top - 20, bounds.Right + 10, bounds.Bottom + 30);
            await editor.Bounds(overlap);
            MinimalNotchChecks.Click(new(overlap.Left + 15, overlap.Bottom - 12), editor.Handle);
            Cursor.Position = away;
            island.ApplyPreferences(prefs with { IslandExpandMode = "hover", MinimalNotch = false, AutoAvoidApps = true, AvoidBrowsers = false,
                AvoidAppPaths = [Path.Combine(AppContext.BaseDirectory, "Pacer.PresentationTests.exe")] });
            await PresentationWait.UntilAsync(() => island.IsMinimalNotch, "The foreground editor overlapping the bar should reduce it");
            clock.Restart();
            await Render(Frame(2));
            Check(island.IsExpandedForAutomation, "A live ending opens from the avoidance line");
            await editor.Bounds(editorRect);
            await WaitForClose(clock);
            Check(!island.IsMinimalNotch, "When the foreground editor moves away mid-peek, close restores the ordinary bar");
            await editor.Bounds(overlap);
            await PresentationWait.UntilAsync(() => island.IsMinimalNotch, "Moving the editor back should restore automatic avoidance");
            clock.Restart();
            await Render(Frame(3));
            await WaitForClose(clock);
            Check(island.IsMinimalNotch, "When the editor still overlaps, close restores the line");
            await MinimalNotchChecks.CheckHoverLineInput(island, editor, away);
            bool edgeChecked = await CheckEdge();
            island.Close();
            await ExpectCollapsed(Frame(1), "User-hidden islands stay closed");
            Check(!island.IsVisible, "An ending must not undo user-hidden visibility");
            Console.WriteLine("PASS fullscreen, hidden island and foreground avoidance during and after endings");
            File.WriteAllText(Path.Combine(output, "task-end-acceptance.json"),
                JsonSerializer.Serialize(new { systemNotifications = false, realKeyboard = true, realMouse = true, foregroundEditor = true,
                    pendingRequest = true, fullscreen = true, avoidanceChangedDuringPeek = true, restoredLineClickThroughAndDwell = true, edgeChecked }));

            async Task<bool> CheckEdge()
            {
                string? executable = new[] { Environment.SpecialFolder.ProgramFilesX86, Environment.SpecialFolder.ProgramFiles,
                    Environment.SpecialFolder.LocalApplicationData }.Select(folder => Path.Combine(Environment.GetFolderPath(folder),
                        "Microsoft/Edge/Application/msedge.exe")).FirstOrDefault(File.Exists);
                if (executable == null) { Console.WriteLine("SKIP real Edge: Microsoft Edge is not installed."); return false; }
                string profile = Directory.CreateTempSubdirectory("pacer-task-end-edge-").FullName;
                using var process = new Process { StartInfo = new(executable) { UseShellExecute = false } };
                try
                {
                    using var job = new OwnedJob();
                    foreach (string arg in new[] { "--user-data-dir=" + profile, "--no-first-run", "--no-default-browser-check",
                        "--disable-background-mode", "--disable-sync", "--app=about:blank" })
                        process.StartInfo.ArgumentList.Add(arg);
                    process.Start(); job.Attach(process);
                    await PresentationWait.UntilAsync(() => { process.Refresh(); return process.MainWindowHandle != IntPtr.Zero; },
                        "The private Edge fixture must provide its own browser window");
                    var hwnd = process.MainWindowHandle;
                    var cover = new ScreenRectangle(bounds.Left - 45, bounds.Top - 55, bounds.Right + 145, bounds.Bottom + 170);
                    Position(cover.Left, cover.Top);
                    MinimalNotchChecks.Click(new(cover.Left + 70, cover.Top + 120), hwnd);
                    await PresentationWait.UntilAsync(() => GetForegroundWindow() == hwnd, "The isolated Edge window must take foreground");
                    Cursor.Position = away;
                    island.ApplyPreferences(prefs with { MinimalNotch = false, AutoAvoidApps = true, AvoidBrowsers = true, AvoidAppPaths = [] });
                    await PresentationWait.UntilAsync(() => island.IsMinimalNotch, "Edge overlap alone must trigger browser avoidance");
                    clock.Restart(); await Render(Frame(0));
                    Check(island.IsExpandedForAutomation && GetForegroundWindow() == hwnd, "The peek must open above Edge and preserve its focus");
                    await WaitForClose(clock);
                    await PresentationWait.UntilAsync(() => island.IsMinimalNotch, "A still-overlapping Edge returns to the avoidance line");
                    clock.Restart(); await Render(Frame(4));
                    Position(work.Left, bounds.Bottom + 45);
                    await WaitForClose(clock);
                    Check(!island.IsMinimalNotch && GetForegroundWindow() == hwnd, "Moving Edge clear during the peek restores the ordinary bar");
                    Console.WriteLine("PASS private Edge window: foreground, overlapping and moved-away restoration");
                    return true;

                    void Position(int x, int y)
                    {
                        Check(SetWindowPos(hwnd, IntPtr.Zero, x, y, cover.Right - cover.Left, cover.Bottom - cover.Top, 0x14),
                            "Only reposition the owned Edge window without activating it");
                    }
                }
                finally { await PresentationWait.RemoveBrowserFixtureAsync(profile); }
            }

            string Page() => ((TextBlock)island.FindName("PageNumber")).Text;
            Pixel PointOn(string name)
            {
                var element = (FrameworkElement)island.FindName(name);
                var point = element.PointToScreen(new Point(element.ActualWidth / 2, element.ActualHeight / 2));
                return new((int)Math.Round(point.X), (int)Math.Round(point.Y));
            }
        }
        finally { island.AllowClose = true; island.Close(); Cursor.Position = cursor; }
    }

    private static EngineSnapshot Snapshot(ulong sequence, int index, string phase, bool notify, bool pending)
    {
        var rows = Enumerable.Range(0, 5).Select(i =>
        {
            string state = i == index ? phase : pending && i == 1 ? "waitingForInput" : "running";
            return new EngineTaskRow("codex:fixture-" + i, "codex", "Fixture task " + i, state, null, null, null, state,
                state == "running" ? "sparkle" : "checkmark.circle", state == "waitingForInput" ? "input" : null, "Fixture", null,
                null, false, null, null, 0, state is "completed" or "interrupted", state == "interrupted" && i == 0, false, null, false);
        }).ToArray();
        string turn = "fixture-turn-" + sequence;
        var tasks = rows.Select((row, i) => new EngineTask(row.Id, row.Provider, "fixture-" + i, turn, null, row.Title, "local", null,
            row.Phase, "unknown", row.Status, row.Model, null, null, null, false, false, null, null, row.Unread, row.Failed, null, null)).ToArray();
        double now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0;
        var requests = rows.Where(row => row.Attention != null).Select(row => new EngineRequest("fixture-request", row.Provider, row.Id, "input", row.Title, now)).ToArray();
        var header = new EngineHeader(4, null, new Dictionary<string, int>(), pending ? "input" : null, null, null, false);
        EngineNotice[] notices = notify ? [new($"{rows[index].Id}:{turn}:{phase}:{(long)now}", phase, "Task ended", "Fixture",
            TaskRowId: rows[index].Id)] : [];
        return new(1, "snapshot", sequence, false, now, tasks, requests, [], [], notices, 4, requests.Length, null, false,
            Presentation: new(rows, 3, 3, 2, header));
    }

    private static void Check(bool condition, string message) { if (!condition) throw new InvalidOperationException(message); }
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern bool SetWindowPos(IntPtr hwnd, IntPtr after, int x, int y, int width, int height, uint flags);
}
