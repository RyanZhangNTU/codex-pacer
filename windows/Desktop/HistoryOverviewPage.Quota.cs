using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using static CodexPacer.Windows.HistoryControls;

namespace CodexPacer.Windows;

internal sealed partial class HistoryOverviewPage
{
    private FrameworkElement quota = null!, noServices = null!;
    private readonly QuotaGrid readings = new() { Margin = new(16, 14, 16, 14) };
    private readonly StackPanel notes = new();
    private readonly Dictionary<(string Provider, string? Group, string Kind), ReadingView> meters = [];
    private readonly Dictionary<(string Provider, string Kind), ServiceNote> issues = [];

    private sealed record QuotaReading(string Provider, string Kind, string Value, string Label, string? Caption = null,
        bool Warns = false, bool Dimmed = false, double? Fraction = null, double? Even = null, string? Group = null,
        string? Help = null);
    private sealed record Notice(string Provider, string Kind, string Message, bool Attention, QuotaConnectionAction[] Actions);

    private void BuildQuota()
    {
        var empty = Text(Ui.Text("provider.none_enabled"), 13);
        empty.Margin = new(14, 0, 14, 0);
        noServices = Surface(new Grid { MinHeight = 44, Children = { empty } });
        noServices.Margin = new(0, 0, 0, 22);
        quota = Section("quota", Labels.Text("quota"), Surface(Stack(0, readings, notes)), () => _ = Host.OpenPane("quota"));
    }

    internal void RefreshServices()
    {
        if (!IsOpen) return;
        refresh.IsEnabled = !Host.Busy;
        var data = Host.Snapshot;
        var providers = Host.EnabledProviders;
        noServices.Visibility = providers.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        quota.Visibility = providers.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
        var values = new List<QuotaReading>();
        var notices = new List<Notice>();
        if (data != null)
        {
            foreach (string id in providers.Distinct())
            {
                var module = data.Modules?.FirstOrDefault(m => m.Provider == id);
                if (module?.ReportsAccountCredits == true) Credits(data, id, values, notices);
                else if (id == "deepseek") Wallet(data, values, notices);
                else Windows(data, id, module?.QuotaGroups, values, notices);
                if (module is { Local: true } && (module.Status is "incompatible" or "unavailable" ||
                    module.Status == "missing" && module.Installed != true))
                    notices.Add(new(id, "problem", Ui.Text("harness." + module.Status), true, []));
            }
        }
        var visible = new List<FrameworkElement>();
        var seen = new HashSet<(string, string?, string)>();
        foreach (var item in values)
        {
            var key = (item.Provider, item.Group, item.Kind);
            if (!seen.Add(key)) continue;
            if (!meters.TryGetValue(key, out var view)) meters[key] = view = new(this, item.Provider);
            view.Update(item);
            visible.Add(view.Button);
        }
        foreach (var key in meters.Keys.Except(seen).ToArray()) meters.Remove(key);
        ArrangeItems(readings, visible);
        var messages = new List<FrameworkElement>();
        var present = new HashSet<(string, string)>();
        foreach (var item in notices)
        {
            var key = (item.Provider, item.Kind);
            if (!present.Add(key)) continue;
            if (!issues.TryGetValue(key, out var view)) issues[key] = view = new(this, item.Provider);
            view.Update(item);
            messages.Add(view);
        }
        foreach (var key in issues.Keys.Except(present).ToArray()) issues.Remove(key);
        ArrangeItems(notes, messages);
    }

    private void Windows(EngineSnapshot data, string id, EngineQuotaGroups? groups, List<QuotaReading> values, List<Notice> notices)
    {
        var dashboards = (data.QuotaDashboard?.Providers ?? []).Where(d => d.Provider == id).ToArray();
        foreach (var dashboard in dashboards)
        {
            foreach (var (kind, reading) in new[] { ("5h", dashboard.FiveHour), ("7d", dashboard.Weekly) })
            {
                if (reading.WindowID == null || reading.RemainingPercent is not double left) continue;
                bool old = reading.Availability == "stale";
                string title = Ui.Text(kind == "5h" ? "settings.window_five_hour" : "settings.window_weekly");
                string? group = groups == null ? null : groups.Options.FirstOrDefault(o => o.Id == groups.Selected)?.Label;
                if (dashboards.Length > 1 || dashboard.GroupWeeks != null) group = reading.BucketName ?? group;
                if (!string.IsNullOrEmpty(group)) title += " · " + group;
                string countdown = Countdown(reading.ResetsAt - data.CapturedAt);
                string caption = old ? Ui.Text("common.not_updated") :
                    reading.ProjectionWarns ? reading.ProjectionInline ?? countdown : countdown;
                values.Add(new(id, kind, reading.ValueText.TrimEnd('%') + "%", title, caption,
                    !old && reading.ProjectionWarns, old, left / 100, old ? null : reading.RemainingTimePercent / 100,
                    dashboards.Length > 1 ? group ?? reading.WindowID : groups?.Selected ?? group));
            }
            if (dashboard.Status is not { State: not "hidden" } status) continue;
            var actions = new List<QuotaConnectionAction>();
            if (id == "claude" && status.State == "error" && data.ClaudeConnection is { State: "signedOut" or "workspaceNeeded" } connection)
                actions.Add(new("connect", Ui.Text(connection.State == "workspaceNeeded" ? "claude.quota.choose_workspace" : "claude.quota.connect"),
                    !connection.Refreshing));
            if (status.State != "loading") actions.AddRange(status.Actions);
            notices.Add(new(id, "connection", status.Message ?? Host.ProviderName(id), status.State == "error", actions.ToArray()));
        }
    }

    private string Countdown(double? seconds)
    {
        if (seconds == null) return Ui.Text("quota.reset_unknown");
        if (seconds <= 0) return Ui.Text("quota.waiting_update");
        if (seconds < 60) return Ui.Text("quota.reset_soon");
        long minutes = (long)seconds / 60, hours = minutes / 60;
        if (hours >= 24) return HistoryLabels.Fill(Ui.Text("quota.reset_days"), hours / 24, hours % 24);
        if (hours > 0) return HistoryLabels.Fill(Ui.Text("quota.reset_hours"), hours, minutes % 60);
        return HistoryLabels.Fill(Ui.Text("quota.reset_minutes"), minutes);
    }

    private void Wallet(EngineSnapshot data, List<QuotaReading> values, List<Notice> notices)
    {
        const string id = "deepseek";
        var status = data.DeepseekConnection?.Status;
        if (data.Wallet is { } wallet)
        {
            string todayText = wallet.Solo?.TodayText ?? Format.Money(wallet.Today + wallet.Elsewhere, wallet.CurrencySymbol);
            if (wallet.Balance != null)
            {
                bool old = wallet.State == "stale", low = wallet.State is "low" or "exhausted";
                string caption = old ? Ui.Text("common.not_updated") : low ? wallet.Subtitle : HistoryLabels.Fill(Ui.Text("deepseek.today"), todayText);
                values.Add(new(id, "balance", wallet.Settings?.BalanceText ?? wallet.CurrencySymbol + wallet.Whole + wallet.Cents,
                    Ui.Text("overview.balance"), caption, low, old));
            }
            else if (status == null) values.Add(new(id, "balance", todayText, Ui.Text("deepseek.group.today")));
            foreach (var budget in wallet.Solo?.Budgets ?? [])
            {
                string? caption = budget.Exceeded ? Ui.Text("deepseek.over") : budget.ProjectionWarns ? budget.ProjectionText :
                    HistoryLabels.Fill(Ui.Text("deepseek.resets_in"), budget.Countdown);
                values.Add(new(id, budget.Kind, budget.Whole + budget.Cents,
                    budget.Kind == "week" ? Ui.Text("overview.week") : budget.Label, caption,
                    budget.Exceeded || budget.ProjectionWarns, Fraction: budget.Fraction, Even: budget.TimeFraction));
            }
        }
        if (status != null)
            notices.Add(new(id, "connection", status.Message, status.Tone == "attention", status.Actions.Count == 0
                ? [new("settings", Ui.Text("common.open_settings"), true)] : status.Actions.ToArray()));
    }

    private HarnessAccountConnection? Account(string id) => (Host.Owner as SettingsWindow)?.OverviewAccount(id);

    private void Credits(EngineSnapshot data, string id, List<QuotaReading> values, List<Notice> notices)
    {
        var account = Account(id);
        var credits = data.AccountCredits?.FirstOrDefault(c => c.Provider == id);
        if (credits?.Presentation is { } presentation && presentation.Lines.FirstOrDefault() is { } line)
        {
            var dial = presentation.Dial;
            bool old = credits.Stale || account?.State == "unavailable";
            values.Add(new(id, "credits", dial.Center, line.Label, old ? Ui.Text("common.not_updated") : dial.Top,
                !old && dial.TopWarns, old, dial.Fraction, Help: dial.AccessibilityLabel));
            return;
        }
        if (account?.Reading != null) return;
        bool busy = account?.Busy == true;
        string message = Ui.Text("harness.account." + (busy ? "reading" : account?.State == "unavailable" ? "unavailable" : "sign_in"));
        notices.Add(new(id, "account", message, false, account?.CanDisconnect == true ? [] :
            [new("signIn", Ui.Text("welcome.module.sign_in"), !busy)]));
    }

    private async Task Perform(string id, string kind)
    {
        if (!IsOpen || Host.Busy) return;
        try
        {
            if (kind == "retry")
            {
                if (id == "deepseek" && Host.Snapshot?.DeepseekConnection is { } connection)
                    await Host.Send("retryDeepSeekBalance", new { balanceContext = connection.Context });
                else await Host.Send("retryQuota", new { provider = id });
            }
            else if (kind == "connect" && Host.Owner is SettingsWindow window) await window.GuideProviderActionAsync(id);
            else if (kind == "signIn" && Account(id) is { Available: true, Busy: false } account) await account.ConnectAsync();
            else await Host.OpenPane(id);
        }
        catch (Exception e) when (Recoverable(e)) { if (IsOpen) Host.ShowIssue("windows.connection.refresh_failed"); }
    }

    private sealed class ServiceNote : StackPanel
    {
        private readonly HistoryOverviewPage page;
        private readonly TextBlock label = Text("", 12);
        private readonly StackPanel buttons = new() { Orientation = Orientation.Horizontal };
        private readonly Dictionary<string, Button> actions = [];
        private readonly HashSet<string> pending = [];

        internal ServiceNote(HistoryOverviewPage page, string provider)
        {
            this.page = page;
            Children.Add(RowDivider(0));
            var icon = new Border { Width = 38, Child = ProviderIcon.Create(provider, 18) };
            label.TextWrapping = TextWrapping.Wrap;
            var row = Row(10, 1, icon, label, buttons);
            row.Margin = new(16, 9, 16, 9);
            Children.Add(row);
        }

        internal void Update(Notice item)
        {
            string prefix = "quota." + item.Provider + ".";
            if (label.Text != item.Message) label.Text = item.Message;
            label.SetResourceReference(TextBlock.ForegroundProperty, item.Attention ? "SettingsWarning" : "SettingsSecondary");
            Identify(label, prefix + item.Kind, page.Host.ProviderName(item.Provider) + " · " + item.Message);
            var views = new List<FrameworkElement>();
            foreach (var action in item.Actions)
            {
                if (!actions.TryGetValue(action.Kind, out var button))
                {
                    string provider = item.Provider, kind = action.Kind;
                    actions[kind] = button = new Button { VerticalAlignment = VerticalAlignment.Center };
                    if (kind == "connect") button.SetResourceReference(StyleProperty, "SettingsProminentButton");
                    button.Click += async (_, _) =>
                    {
                        if (!button.IsEnabled || !page.IsOpen) return;
                        pending.Add(kind);
                        button.IsEnabled = false;
                        try { await page.Perform(provider, kind); }
                        finally
                        {
                            pending.Remove(kind);
                            if (page.IsOpen) page.RefreshServices();
                        }
                    };
                }
                button.Content = action.Title;
                button.IsEnabled = action.Enabled && !pending.Contains(action.Kind) && !page.Host.Busy;
                button.Margin = new(views.Count == 0 ? 0 : 10, 0, 0, 0);
                Identify(button, prefix + action.Kind, action.Title);
                views.Add(button);
            }
            foreach (var key in actions.Keys.Where(k => !views.Contains(actions[k])).ToArray()) actions.Remove(key);
            ArrangeItems(buttons, views);
        }
    }

    private sealed class ReadingView
    {
        private readonly TextBlock value = Value(""), label = Note(""), caption = Text("", 11, true);
        private readonly HistoryOverviewPage page;
        private readonly Grid dial = new() { Width = 38, Height = 38 };
        private readonly FrameworkElement icon;
        private readonly HistoryDecoration ring;
        private QuotaReading? shown;
        internal Button Button { get; }

        internal ReadingView(HistoryOverviewPage page, string provider)
        {
            this.page = page;
            icon = ProviderIcon.Create(provider, 18);
            ring = new(Draw);
            dial.Children.Add(ring);
            dial.Children.Add(icon);
            var face = Stack(1, Row(5, 1, value, label), caption);
            face.VerticalAlignment = VerticalAlignment.Center;
            Button = page.Plain("", "", () => _ = page.Host.OpenQuota(provider));
            Button.Content = Row(10, 1, dial, face);
            Button.Margin = new(-6);
            Button.Padding = new(5);
            Button.MouseEnter += (_, _) => Button.SetResourceReference(Control.BackgroundProperty, "SettingsFill");
            Button.MouseLeave += (_, _) => Button.ClearValue(Control.BackgroundProperty);
        }

        internal void Update(QuotaReading item)
        {
            if (shown == item) return;
            shown = item;
            value.Text = item.Value;
            value.SetResourceReference(TextBlock.ForegroundProperty, item.Dimmed ? "SettingsSecondary" : "SettingsPrimary");
            label.Text = item.Label;
            caption.Text = item.Caption ?? "";
            caption.Visibility = item.Caption == null ? Visibility.Collapsed : Visibility.Visible;
            caption.SetResourceReference(TextBlock.ForegroundProperty, item.Warns ? "SettingsWarning" : "SettingsSecondary");
            dial.Opacity = item.Dimmed ? .55 : 1;
            icon.Width = icon.Height = item.Fraction == null ? 26 : 18;
            ring.InvalidateVisual();
            string group = item.Group == null ? "" : "." + item.Group;
            string name = string.Join(", ", new[] { page.Host.ProviderName(item.Provider), item.Label, item.Value, item.Caption }
                .Where(s => !string.IsNullOrEmpty(s)));
            Identify(Button, "quota." + item.Provider + group + "." + item.Kind, name);
            AutomationProperties.SetHelpText(Button, item.Help ?? "");
        }

        private void Draw(DrawingContext dc, HistoryPalette palette, Rect area)
        {
            if (shown?.Fraction is not double fraction) return;
            const double radius = 17.25, width = 3.5;
            var center = new Point(area.Width / 2, area.Height / 2);
            Point At(double share, double r = radius)
            {
                double angle = 2 * Math.PI * Math.Clamp(share, 0, 1);
                return new(center.X + r * Math.Sin(angle), center.Y - r * Math.Cos(angle));
            }
            dc.DrawEllipse(null, new Pen(HistoryPalette.Fade(palette.Primary, .1), width), center, radius, radius);
            var pen = new Pen(palette.Service(shown.Provider), width) { StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round };
            if (fraction >= 1) dc.DrawEllipse(null, pen, center, radius, radius);
            else if (fraction > 0)
            {
                var arc = new StreamGeometry();
                using (var path = arc.Open())
                {
                    path.BeginFigure(At(0), false, false);
                    path.ArcTo(At(fraction), new(radius, radius), 0, fraction > .5, SweepDirection.Clockwise, true, false);
                }
                dc.DrawGeometry(null, pen, arc);
            }
            if (shown.Even is double tick)
                dc.DrawLine(new Pen(HistoryPalette.Fade(palette.Primary, .75), 2) { StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round },
                    At(tick, radius - 2.5), At(tick, radius + 2.5));
        }
    }

    internal static int Columns(int items, double width)
    {
        if (items == 0) return 1;
        int fit = Math.Max(1, (int)((width + 14) / (148 + 14)));
        int lines = (items + fit - 1) / fit;
        return (items + lines - 1) / lines;
    }

    private sealed class QuotaGrid : Panel
    {
        private int columns;
        private readonly List<double> heights = [];
        protected override Size MeasureOverride(Size availableSize)
        {
            double width = double.IsFinite(availableSize.Width) ? availableSize.Width : 600;
            columns = Columns(Children.Count, width);
            double cell = Math.Max(0, (width - 14 * (columns - 1)) / columns);
            heights.Clear();
            for (int i = 0; i < Children.Count; ++i)
            {
                if (i % columns == 0) heights.Add(0);
                var child = Children[i];
                child.Measure(new(cell, double.PositiveInfinity));
                heights[^1] = Math.Max(heights[^1], child.DesiredSize.Height);
            }
            return new(width, heights.Sum() + Math.Max(0, heights.Count - 1) * 16);
        }
        protected override Size ArrangeOverride(Size finalSize)
        {
            double width = Math.Max(0, (finalSize.Width - 14 * (columns - 1)) / columns);
            double y = 0;
            for (int i = 0; i < Children.Count; i++)
            {
                int line = i / columns;
                Children[i].Arrange(new Rect(i % columns * (width + 14), y, width, heights[line]));
                if (i % columns == columns - 1) y += heights[line] + 16;
            }
            return finalSize;
        }
    }
}
