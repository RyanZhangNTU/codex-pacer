using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using static CodexPacer.Windows.HistoryPageParts;

namespace CodexPacer.Windows;

internal sealed class HistoryServiceChips : Panel
{
    private readonly StackPanel row = new() { Orientation = Orientation.Horizontal };
    private readonly ComboBox menu;
    private readonly HistoryControls kit;
    private readonly string chipPrefix;
    private readonly Action<string?> select;
    private readonly Dictionary<string, Button> buttons = [];
    private string[] ids = [], titles = [];
    private string? active;
    private Button? returnTo;
    private bool updating;

    internal HistoryServiceChips(HistoryControls kit, string prefix, Action<string?> select,
        bool alignRight = false, string chip = "provider")
    {
        this.kit = kit;
        this.select = select;
        chipPrefix = prefix + chip + ".";
        Height = 26;
        VerticalAlignment = VerticalAlignment.Center;
        HorizontalAlignment = alignRight ? HorizontalAlignment.Right : HorizontalAlignment.Left;
        menu = Identify(new ComboBox { Visibility = Visibility.Hidden }, prefix + "services.menu",
            kit.Format.Labels.Catalog.Text("layout.quota_component.service"));
        menu.SelectionChanged += (_, _) =>
        {
            if (updating || (uint)menu.SelectedIndex >= ids.Length) return;
            string id = ids[menu.SelectedIndex];
            select(id == "" ? null : id);
        };
        Children.Add(row);
        Children.Add(menu);
    }

    internal double ChipsWidth => row.DesiredSize.Width;
    internal void CloseMenu() => menu.IsDropDownOpen = false;

    protected override Size MeasureOverride(Size available)
    {
        // Keep the hidden row measurable, so it comes back as soon as it fits.
        row.Measure(new(double.PositiveInfinity, Height));
        menu.Measure(available);
        return ChipsWidth <= available.Width ? row.DesiredSize : menu.DesiredSize;
    }

    protected override Size ArrangeOverride(Size finalSize)
    {
        bool fits = ChipsWidth <= finalSize.Width + .5;
        var bounds = new Rect(finalSize);
        if (fits)
        {
            row.Visibility = Visibility.Visible;
            row.Arrange(bounds);
            if (menu.IsKeyboardFocusWithin || menu.IsDropDownOpen)
            {
                CloseMenu();
                (returnTo ?? buttons.GetValueOrDefault(active ?? ""))?.Focus();
            }
            menu.Visibility = Visibility.Hidden;
        }
        else
        {
            menu.Visibility = Visibility.Visible;
            menu.Arrange(bounds);
            if (row.IsKeyboardFocusWithin)
            {
                returnTo = buttons.Values.FirstOrDefault(b => b.IsKeyboardFocusWithin);
                menu.Focus();
            }
            row.Visibility = Visibility.Hidden;
        }
        return finalSize;
    }

    internal void Update(IEnumerable<string> services, string? selected, Func<string, string> name, bool includeAll)
    {
        ids = services.Distinct().ToArray();
        if (includeAll && selected != null && !ids.Contains(selected)) ids = [.. ids, selected];
        if (includeAll && ids.Length <= 1 && selected == null) ids = [];
        else if (includeAll) ids = ["", .. ids];
        Visibility = ids.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        List<FrameworkElement> items = [];
        var options = new string[ids.Length];
        foreach (string id in ids)
        {
            string? provider = id == "" ? null : id;
            string title = provider == null ? kit.Format.Labels.Text("all") : name(id);
            options[items.Count] = provider == null ? kit.Format.Labels.Text("allServices") : title;
            bool chosen = provider == selected;
            if (!buttons.TryGetValue(id, out var button))
            {
                button = kit.Chip(title, provider, chosen, () => select(provider));
                Identify(button, chipPrefix + (provider ?? "all"));
                buttons.Add(id, button);
            }
            else if (!Equals(button.Tag, (title, chosen))) kit.UpdateChip(button, title, provider, chosen);
            button.Margin = new(items.Count == 0 ? 0 : 6, 0, 0, 0);
            items.Add(button);
        }
        foreach (string key in buttons.Keys.Except(ids).ToArray()) buttons.Remove(key);
        ArrangeRows(row, items);
        if (active != selected || returnTo != null && !items.Contains(returnTo)) returnTo = null;
        active = selected;
        updating = true;
        try
        {
            if (!titles.SequenceEqual(options)) menu.ItemsSource = titles = options;
            menu.SelectedIndex = Array.IndexOf(ids, selected ?? "");
        }
        finally { updating = false; }
    }
}
