using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;

namespace CodexPacer.Windows;

internal sealed partial class SettingsWindow
{
    private StackPanel? quotaPanel;
    private readonly List<ComboBox> quotaMenus = [];
    private sealed record QuotaCardState(string Id, CompactQuotaSettings Quota, CompactSharedSettings Shared, CompactQuotaService[] Services);
    private QuotaCardState? quotaCardState;
    private readonly List<(ComboBox Menu, string Provider)> creditBarMenus = [];

    private void RefreshQuotaCard(CompactProjection projection, string id)
    {
        if (quotaPanel == null || projection.Settings is not { } settings || !settings.Quotas.TryGetValue(id, out var quota)) return;
        // Credit figures live in preferences, not the layout, so a rollback resets them here.
        bool wasSynchronizing = synchronizing; synchronizing = true;
        try { foreach (var (menu, provider) in creditBarMenus) menu.SelectedValue = session.Current.Credits(provider).Bar; }
        finally { synchronizing = wasSynchronizing; }
        var services = projection.QuotaServices;
        var shared = settings.Shared ?? new(true, true);
        if (quotaCardState is { } old && old.Id == id && old.Quota == quota && old.Shared == shared &&
            old.Services.Length == services.Length && old.Services.Zip(services).All(pair =>
                pair.First with { Periods = pair.Second.Periods } == pair.Second && pair.First.Periods.SequenceEqual(pair.Second.Periods))) return;
        var focused = quotaPanel.IsKeyboardFocusWithin && Keyboard.FocusedElement is DependencyObject focus ? AutomationProperties.GetAutomationId(focus) : null;
        quotaCardState = new(id, quota, shared, services);
        foreach (var menu in quotaMenus) editors.Remove(menu);
        var rows = quotaPanel;
        quotaMenus.Clear(); creditBarMenus.Clear(); rows.Children.Clear();
        void Row(FrameworkElement content)
        { rows.Children.Add(Hairline(14)); rows.Children.Add(CompactInspectorRow(content)); }
        bool dual = quota.Second != null, ring = quota.Show != "numberOnly";
        var selections = quota.Second is { } second ? new[] { quota.First, second } : [quota.First];
        CompactQuotaService Service(CompactServiceSelection row) => services.First(service => service.Provider == row.Provider);
        string Q(string key) => ui.Text("layout.quota_component." + key);
        string Period(string period) => ui.Text(period == "5h" ? "settings.window_five_hour" : "settings.window_weekly");
        string BalanceLabel(CompactQuotaService service) => ui.Text(service.Provider == "deepseek"
            ? (ring ? "deepseek.mode.budget" : "deepseek.mode.balance") : "harness.credits");
        // One service: "Codex · 5 hours + 7 days"; two: "Codex 7 days · DeepSeek Budget".
        // With one of two services off, the bar draws the other alone, and so does the summary.
        var shown = selections.Where(row => Service(row).Enabled).ToArray();
        if (shown.Length == 0) shown = selections;
        string Summary(CompactServiceSelection row)
        {
            var service = Service(row);
            bool pair = shown.Length == 2;
            string content = !service.Windowed ? BalanceLabel(service)
                : pair ? (service.Periods.Length > 0 ? Period(service.Periods.Length == 1 ? service.Periods[0] : row.Period) : "")
                : string.Join(" + ", service.Periods.Select(Period));
            if (content.Length == 0) return service.Name;
            return pair ? service.Name + " " + content : service.Name + " · " + content;
        }
        quotaSummary!.Text = string.Join(" · ", shown.Select(Summary));
        // One service explains what its ring and number show; two services do not.
        string? Hint(CompactQuotaService service)
        {
            if (dual) return null;
            if (!service.Windowed) return Q(service.Provider == "deepseek" ? "hint.budget" : "hint.credits");
            return service.Periods.Length switch
            {
                1 => Q("hint.only").Replace("%@", Period(service.Periods[0])),
                2 => Q(ring ? "hint.split" : "hint.periods"),
                _ => null
            };
        }
        void Note(string text) { var note = Detail(text); note.Margin = new Thickness(0); Row(note); }
        void IdentifyControl(FrameworkElement control, string field, string name)
        {
            string key = "compact.quota." + field;
            Identify(control, key, name);
            if (key == focused) _ = control.Dispatcher.InvokeAsync(() => { if (control.IsVisible && control.IsEnabled) control.Focus(); });
        }
        Task Edit(string field, string value, int? offset = null, bool all = false) =>
            EditCompact(new(all ? "shared" : "quota", all ? null : id, Offset: offset, Field: field, Value: value));
        void Segments(string field, string label, string current, (string Value, string Label)[] choices, bool all = false, string? hint = null)
        {
            var track = new CompactSegmentTrack();
            foreach (var choice in choices)
            {
                var button = track.AddChoice(this, field, choice.Label); button.ToolTip = choice.Label; button.IsChecked = current == choice.Value;
                IdentifyControl(button, field + "." + choice.Value, choice.Label);
                button.Checked += async (_, _) =>
                {
                    if (!synchronizing && button.IsVisible && button.IsEnabled && compactSelected == id)
                        await Edit(field, choice.Value, all: all);
                };
            }
            Row(CompactSegmentOption(label, track, hint));
        }
        ComboBox Menu(string field, int row, string label, string selected, (string Value, string Label)[] choices)
        {
            var menu = new ComboBox { SelectedValuePath = "Tag" };
            quotaMenus.Add(menu); editors.Add(menu);
            IdentifyControl(menu, field + "." + row, label);
            foreach (var choice in choices) menu.Items.Add(new ComboBoxItem { Tag = choice.Value, Content = choice.Label });
            menu.SelectedValue = selected;
            menu.SelectionChanged += async (_, _) =>
            {
                if (!synchronizing && menu.IsVisible && menu.IsEnabled && compactSelected == id && menu.SelectedValue is string value)
                    await Edit(field, value, row);
            };
            return menu;
        }

        // The bar hides the component only when all its services are off.
        if (!selections.Any(row => Service(row).Enabled))
            foreach (var service in selections.Select(Service))
                Note(Q("disabled").Replace("%1$@", service.Name).Replace("%2$@", service.Name));
        Segments("track", Q("track"), dual ? "two" : "one", [("one", Q("one")), ("two", Q("two"))]);
        for (int index = 0; index < selections.Length; index++)
        {
            var selected = selections[index]; var service = Service(selected);
            string label = Q(!dual ? "service" : index == 0 ? (ring ? "outer" : "service1") : ring ? "inner" : "service2");
            TextBlock? hint = null;
            if (Hint(service) is { } text) { hint = Detail(text); IdentifyControl(hint, "hint", text); }
            var menus = new Grid(); menus.ColumnDefinitions.Add(new ColumnDefinition());
            menus.Children.Add(Menu("service", index, label, selected.Provider, services.Select(s =>
                (s.Provider, s.Enabled ? s.Name : Q("disabled_name").Replace("%@", s.Name))).ToArray()));
            FrameworkElement? period = null;
            if (dual && service.Periods.Length > 1)
                period = Menu("period", index, label + " · " + Q("period"), selected.Period, service.Periods.Select(p => (p, Period(p))).ToArray());
            else if (dual && service.Periods.Length == 1) period = Detail(Period(service.Periods[0]));
            else if (dual && !service.Windowed) period = Detail(BalanceLabel(service));
            if (period != null)
            {
                if (period is TextBlock fixedPeriod) fixedPeriod.FontSize = 12.5;
                period.Margin = new Thickness(6, 0, 0, 0); Grid.SetColumn(period, 1);
                menus.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto }); menus.Children.Add(period);
            }
            Row(new QuotaServiceRow(Label(label, 13), hint, menus));
        }
        if (!session.Current.TaskbarMode)
            Segments("show", Q("show"), quota.Show, new[] { "ringAndNumber", "ringOnly", "numberOnly" }.Select(key => (key, Q("show." + key))).ToArray());
        if (!session.Current.TaskbarMode && quota.Show != "ringOnly")
        {
            if (selections.Select(Service).Any(s => s.Windowed))
                Segments("number", Q("number"), quota.Number, [("remaining", ui.Text("settings.remaining_quota")), ("pace", ui.Text("quota.pace"))]);
            var creditModules = CreditModules();
            foreach (var service in selections.Select(Service).Where(s => creditModules.Contains(s.Provider)))
            {
                string provider = service.Provider, title = service.Name + " · " + ui.Text("credits.option.bar");
                var figure = new ComboBox { SelectedValuePath = "Tag", Margin = new Thickness(0, 6, 0, 0) };
                quotaMenus.Add(figure); editors.Add(figure); creditBarMenus.Add((figure, provider));
                IdentifyControl(figure, "creditBar." + provider, title);
                foreach (string value in HarnessCreditsChoice.Figures)
                    figure.Items.Add(new ComboBoxItem { Tag = value, Content = ui.Text("credits.figure." + value) });
                figure.SelectedValue = session.Current.Credits(provider).Bar;
                figure.SelectionChanged += async (_, _) =>
                {
                    if (!synchronizing && figure.IsVisible && figure.IsEnabled && compactSelected == id && figure.SelectedValue is string value)
                        await ChangeCredits(provider, choice => choice with { Bar = value });
                };
                var stack = new StackPanel(); stack.Children.Add(Label(title, 13)); stack.Children.Add(figure); Row(stack);
            }
            if (!selections.Select(Service).Any(s => s.Windowed) && dual) Row(Label(Q("number"), 13));
            if (dual) foreach (var service in selections.Select(Service).Where(s => !s.Windowed)) Note(Q("balance").Replace("%@", service.Name));
            if (dual || Service(quota.First).Periods.Length == 2)
            {
                Segments("numberFrom", Q("source"), quota.NumberFrom,
                    [("first", dual ? Service(quota.First).Name : Period("5h")),
                     ("second", dual ? Service(quota.Second!).Name : Period("7d")), ("alternate", Q("alternate"))],
                    hint: ring ? Q(dual ? "dim_ring" : "dim_arc") : null);
            }
        }
        var section = Label(Q("shared"), 12, FontWeights.SemiBold); section.Margin = new Thickness(0, 6, 0, 0);
        section.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary"); Row(section);
        Segments("paceTick", ui.Text("layout.option.pace_tick"), shared.PaceTick ? "true" : "false",
            [("true", ui.Text("layout.option.show")), ("false", ui.Text("layout.option.hide"))], all: true);
        Segments("lowColor", ui.Text("layout.option.low_color"), shared.LowColor ? "true" : "false",
            [("true", ui.Text("layout.option.low_color.on")), ("false", ui.Text("layout.option.low_color.off"))], all: true, hint: ui.Text("layout.option.low_color_hint"));
    }

    private sealed class QuotaServiceRow : Panel
    {
        private readonly StackPanel heading = new();
        private readonly TextBlock title;
        private readonly Grid menus;
        private readonly bool hasHint;
        private bool stacked;

        internal QuotaServiceRow(TextBlock title, TextBlock? hint, Grid menus)
        {
            this.title = title; this.menus = menus; hasHint = hint != null;
            heading.Children.Add(title); if (hint != null) heading.Children.Add(hint);
            Children.Add(heading); Children.Add(menus);
        }

        protected override Size MeasureOverride(Size available)
        {
            var open = new Size(double.PositiveInfinity, available.Height);
            heading.Measure(open); menus.Measure(open);
            double menuWidth = menus.DesiredSize.Width, titleWidth = title.DesiredSize.Width;
            double width = double.IsFinite(available.Width) ? available.Width : heading.DesiredSize.Width + 8 + menuWidth;
            // Measure both sides at full width before deciding, even if the last layout stacked them.
            stacked = !hasHint && titleWidth + 8 + menuWidth > width;
            // Offer the menus all the room they may take, not their last width: a menu whose
            // selection arrives later re-measures within this, so it can still grow into it.
            menus.Measure(new Size(stacked ? width : Math.Max(0, width - titleWidth - 8), available.Height));
            heading.Measure(new Size(stacked ? width : Math.Max(0, width - menus.DesiredSize.Width - 8), available.Height));
            double height = stacked ? heading.DesiredSize.Height + 6 + menus.DesiredSize.Height : Math.Max(heading.DesiredSize.Height, menus.DesiredSize.Height);
            return new Size(width, height);
        }

        protected override Size ArrangeOverride(Size final)
        {
            var menu = menus.DesiredSize; double textHeight = heading.DesiredSize.Height;
            // Side by side, the shorter side centers on the taller one, as in the Mac's HStack.
            double top = stacked ? 0 : Math.Max(0, (menu.Height - textHeight) / 2);
            double menuTop = stacked ? textHeight + 6 : Math.Max(0, (textHeight - menu.Height) / 2);
            heading.Arrange(new Rect(0, top, stacked ? final.Width : Math.Max(0, final.Width - menu.Width - 8), textHeight));
            menus.Arrange(new Rect(stacked ? 0 : final.Width - menu.Width, menuTop, menu.Width, menu.Height));
            return final;
        }
    }
}
