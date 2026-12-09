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

    private void RefreshQuotaCard(CompactProjection projection, string id)
    {
        if (quotaPanel == null || projection.Settings is not { } settings || !settings.Quotas.TryGetValue(id, out var quota)) return;
        var services = projection.QuotaServices;
        var shared = settings.Shared ?? new(true, true);
        if (quotaCardState is { } old && old.Id == id && old.Quota == quota && old.Shared == shared &&
            old.Services.Length == services.Length && old.Services.Zip(services).All(pair =>
                pair.First with { Periods = pair.Second.Periods } == pair.Second && pair.First.Periods.SequenceEqual(pair.Second.Periods))) return;
        var focused = quotaPanel.IsKeyboardFocusWithin && Keyboard.FocusedElement is DependencyObject focus ? AutomationProperties.GetAutomationId(focus) : null;
        quotaCardState = new(id, quota, shared, services);
        foreach (var menu in quotaMenus) editors.Remove(menu);
        quotaMenus.Clear(); quotaPanel.Children.Clear();
        var rows = new StackPanel { Margin = new Thickness(14, 0, 14, 12) };
        quotaPanel.Children.Add(Hairline(14)); quotaPanel.Children.Add(rows);
        bool dual = quota.Second != null, ring = quota.Show != "numberOnly";
        var selections = quota.Second is { } second ? new[] { quota.First, second } : [quota.First];
        CompactQuotaService Service(CompactServiceSelection row) => services.First(service => service.Provider == row.Provider);
        string Q(string key) => ui.Text("layout.quota_component." + key);
        string Period(string period) => ui.Text(period == "5h" ? "settings.window_five_hour" : "settings.window_weekly");
        string BalanceLabel(CompactQuotaService service) => ui.Text(service.Provider == "deepseek"
            ? (ring ? "deepseek.mode.budget" : "deepseek.mode.balance") : "harness.credits");
        // One service: "Codex · 5 hours + 7 days"; two: "Codex 7 days · DeepSeek Budget".
        string Summary(CompactServiceSelection row)
        {
            var service = Service(row);
            string content = !service.Windowed ? BalanceLabel(service)
                : dual ? (service.Periods.Length > 0 ? Period(service.Periods.Length == 1 ? service.Periods[0] : row.Period) : "")
                : string.Join(" + ", service.Periods.Select(Period));
            if (content.Length == 0) return service.Name;
            return dual ? service.Name + " " + content : service.Name + " · " + content;
        }
        quotaSummary!.Text = string.Join(" · ", selections.Select(Summary));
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
        void Note(string text) { var note = Detail(text); note.Margin = new Thickness(0, 5, 0, 0); rows.Children.Add(note); }
        void Heading(string label)
        {
            var title = Label(label, 13); title.Margin = new Thickness(0, 10, 0, 5); rows.Children.Add(title);
        }
        void IdentifyControl(FrameworkElement control, string field, string name)
        {
            string key = "compact.quota." + field;
            Identify(control, key, name);
            if (key == focused) _ = control.Dispatcher.InvokeAsync(() => { if (control.IsVisible && control.IsEnabled) control.Focus(); });
        }
        Task Edit(string field, string value, int? offset = null, bool all = false) =>
            EditCompact(new(all ? "shared" : "quota", all ? null : id, Offset: offset, Field: field, Value: value));
        void Segments(string field, string label, string current, (string Value, string Label)[] choices, bool all = false)
        {
            Heading(label);
            var choicesPanel = new StackPanel { Orientation = Orientation.Horizontal };
            var track = new Border { Child = choicesPanel, CornerRadius = new CornerRadius(8), Padding = new Thickness(2) };
            track.SetResourceReference(Border.BackgroundProperty, "SettingsFill"); rows.Children.Add(new Viewbox
            {
                Child = track, HorizontalAlignment = HorizontalAlignment.Left,
                StretchDirection = StretchDirection.DownOnly
            });
            foreach (var choice in choices)
            {
                var button = new RadioButton { Style = (Style)FindResource("SettingsSegmentChoice"), GroupName = field,
                    Content = choice.Label, ToolTip = choice.Label,
                    Padding = new Thickness(7, 0, 7, 0), IsChecked = current == choice.Value };
                IdentifyControl(button, field + "." + choice.Value, choice.Label);
                button.Checked += async (_, _) =>
                {
                    if (!synchronizing && button.IsVisible && button.IsEnabled && compactSelected == id)
                        await Edit(field, choice.Value, all: all);
                };
                choicesPanel.Children.Add(button);
            }
        }
        ComboBox Menu(string field, int row, string label, string selected, (string Value, string Label)[] choices)
        {
            var menu = new ComboBox { SelectedValuePath = "Tag", Margin = new Thickness(0, 0, 4, 0) };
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

        foreach (var service in selections.Select(Service).Where(service => !service.Enabled))
            Note(Q("disabled").Replace("%1$@", service.Name).Replace("%2$@", service.Name));
        Segments("track", Q("track"), dual ? "two" : "one", [("one", Q("one")), ("two", Q("two"))]);
        for (int index = 0; index < selections.Length; index++)
        {
            var selected = selections[index]; var service = Service(selected);
            string label = Q(!dual ? "service" : index == 0 ? (ring ? "outer" : "service1") : ring ? "inner" : "service2");
            Heading(label);
            if (Hint(service) is { } hint)
            {
                var line = Detail(hint); line.Margin = new Thickness(0, -2, 0, 6);
                IdentifyControl(line, "hint", hint); rows.Children.Add(line);
            }
            var row = new WrapPanel(); rows.Children.Add(row);
            row.Children.Add(Menu("service", index, label, selected.Provider, services.Select(s =>
                (s.Provider, s.Enabled ? s.Name : Q("disabled_name").Replace("%@", s.Name))).ToArray()));
            if (dual && service.Periods.Length > 1)
                row.Children.Add(Menu("period", index, label + " · " + Q("period"), selected.Period, service.Periods.Select(p => (p, Period(p))).ToArray()));
            else if (dual && service.Periods.Length == 1) row.Children.Add(Detail(Period(service.Periods[0])));
            else if (dual && !service.Windowed) row.Children.Add(Detail(BalanceLabel(service)));
        }
        Segments("show", Q("show"), quota.Show, new[] { "ringAndNumber", "ringOnly", "numberOnly" }.Select(key => (key, Q("show." + key))).ToArray());
        if (quota.Show != "ringOnly")
        {
            if (selections.Select(Service).Any(s => s.Windowed))
                Segments("number", Q("number"), quota.Number, [("remaining", ui.Text("settings.remaining_quota")), ("pace", ui.Text("quota.pace"))]);
            else if (dual) Heading(Q("number"));
            if (dual) foreach (var service in selections.Select(Service).Where(s => !s.Windowed)) Note(Q("balance").Replace("%@", service.Name));
            if (dual || Service(quota.First).Periods.Length == 2)
            {
                Segments("numberFrom", Q("source"), quota.NumberFrom,
                    [("first", dual ? Service(quota.First).Name : Period("5h")),
                     ("second", dual ? Service(quota.Second!).Name : Period("7d")), ("alternate", Q("alternate"))]);
                if (ring) Note(Q(dual ? "dim_ring" : "dim_arc"));
            }
        }
        rows.Children.Add(Hairline(0));
        Heading(Q("shared"));
        Segments("paceTick", ui.Text("layout.option.pace_tick"), shared.PaceTick ? "true" : "false",
            [("true", ui.Text("layout.option.show")), ("false", ui.Text("layout.option.hide"))], all: true);
        Segments("lowColor", ui.Text("layout.option.low_color"), shared.LowColor ? "true" : "false",
            [("true", ui.Text("layout.option.low_color.on")), ("false", ui.Text("layout.option.low_color.off"))], all: true);
        Note(ui.Text("layout.option.low_color_hint"));
    }
}
