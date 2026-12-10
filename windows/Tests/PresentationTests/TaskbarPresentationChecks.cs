using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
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
        var window = new IslandWindow(engine, true, false, animationOverride: false, presence: presence,
            screenGeometry: display == null ? null : () => display.Geometry, openConversation: (_, row) =>
            { opened = row.Id; return Task.FromResult(true); })
        {
            AllowClose = true, TaskbarIconAnchor = uid => uid == 1 ? primary : extra,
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
        void Snapshot(bool notice = false, bool unread = false) => window.ReceiveSnapshot(new(1, "snapshot", ++sequence, true, sequence,
            [], [], [], [], notice ? [new("notice-" + sequence, "completed", row.Title, "", Alert: alert)] : [], 0, 0, null, false,
            new([row with { Unread = unread }], 3, 3, 1, header, "1", CanMarkRead: unread),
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
        void CheckFrame(TaskbarAnchor anchor, double width, double height)
        {
            var expected = anchor.Frame(width, height);
            var actual = window.VisibleScreenBounds;
            Check(Math.Abs(expected.X - actual.X) < 1 && Math.Abs(expected.Y - actual.Y) < 1
                && Math.Abs(expected.Width - actual.Width) < 1 && Math.Abs(expected.Height - actual.Height) < 1,
                $"Expected tray frame {expected} at {anchor.Dpi} DPI, got {actual}.");
        }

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

            Click(2, 1000);
            await window.WaitForPresentationAsync();
            Check(window.IsVisible && window.TaskbarPanelOpen && !window.Header.IsVisible && !window.Strip.IsVisible && !window.RecenterButton.IsVisible,
                "Clicking an extra icon opens just the expanded panel");
            CheckFrame(extra, window.LogicalTarget.Width, window.LogicalTarget.Height);
            Snapshot(notice: true, unread: true);
            Check(!window.ShowingAlert, "The open panel suppresses task alerts");
            using (var menu = Menu(true))
                Check(Labels(menu).SequenceEqual(TaskbarLabels(true)) && menu.Items[1].Enabled,
                    "The open menu offers Close Panel and enables Mark All Read");
            Escape();
            Check(!window.IsVisible && !window.TaskbarPanelOpen, "Esc closes the panel");

            Click(1, 2000); window.TaskbarDeactivated(2100); Click(1, 2200);
            Check(!window.IsVisible, "The click following a deactivation-close leaves the panel closed");
            Click(1, 3000); window.TaskbarDeactivated(3100); Click(1, 3501);
            Check(window.TaskbarPanelOpen, "A later click opens the panel after deactivation");
            window.PinButton.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            window.TaskbarDeactivated(3600);
            Check(window.TaskbarPanelOpen, "A pinned panel stays open on deactivation");
            Click(2, 3700);
            Check(!window.IsVisible, "A second tray click closes a pinned panel");
            using (var menu = Menu(true)) menu.Items[0].PerformClick();
            Check(window.TaskbarPanelOpen, "Open Panel in the context menu uses the clicked icon");
            using (var menu = Menu(true)) menu.Items[0].PerformClick();
            Check(!window.IsVisible, "Close Panel in the context menu dismisses the panel");

            Snapshot(notice: true);
            await window.WaitForPresentationAsync();
            Check(window.IsVisible && window.ShowingAlert && !window.TaskbarPanelOpen && delay == TimeSpan.FromSeconds(5),
                "A closed Taskbar panel allows a five-second alert");
            CheckFrame(primary, 580, 86);
            Hover(true);
            Check(deadline?.IsEnabled == false && window.ShowingAlert && !window.TaskbarPanelOpen,
                "Hover holds the alert without opening the panel");
            Hover(false);
            Check(deadline?.IsEnabled == true && delay == TimeSpan.FromSeconds(1.5), "Leaving the alert resumes dismissal");
            window.AlertAction.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            await PresentationWait.UntilAsync(() => opened == row.Id, "Clicking the Taskbar alert opens the conversation");
            Check(!window.IsVisible && !window.ShowingAlert, "Clicking the alert dismisses it");

            window.ApplyPreferences(preferences with { IslandAlertPopups = false });
            Snapshot(notice: true);
            Check(!window.ShowingAlert && !window.IsVisible, "The alert popup preference applies to Taskbar");
            window.ApplyPreferences(preferences with { TaskbarMode = false });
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
}
