using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using static CodexPacer.Windows.HistoryControls;

namespace CodexPacer.Windows;

internal static class HistoryPageParts
{
    internal static T Identify<T>(T item, string id, string? name = null) where T : FrameworkElement
    {
        AutomationProperties.SetAutomationId(item, id);
        if (name != null) AutomationProperties.SetName(item, name);
        return item;
    }

    internal static TextBlock Heading(string name, string id)
    {
        var title = Identify(Text(name, 22, weight: FontWeights.Bold), id);
        AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level1);
        return title;
    }

    internal static Grid Selection(FrameworkElement content, double radius)
    {
        var fill = new HistoryDecoration((dc, p, rect) => dc.DrawRoundedRectangle(
            HistoryPalette.Fade(p.Primary, .08), p.HighContrast ? HistoryDrawing.Stroke(p.Highlight, 2) : null, rect, radius, radius))
            { IsHitTestVisible = false };
        return new Grid { Children = { fill, content } };
    }

    internal static void Selected(Grid row, Button button, bool selected, UiText ui)
    {
        row.Children[0].Visibility = selected ? Visibility.Visible : Visibility.Collapsed;
        AutomationProperties.SetItemStatus(button, selected ? ui.Text("main.panel.selected") : "");
    }

    internal static Button Flat(string id, Action click, double height)
    {
        var button = Identify(new Button { Height = height, Padding = new(0), Cursor = Cursors.Hand }, id);
        button.SetResourceReference(FrameworkElement.StyleProperty, "SettingsSidebarButton");
        button.Click += (_, _) => click();
        return button;
    }

    // Keep the controls in place when a list gains, loses or reorders rows.
    internal static void ArrangeRows(Panel panel, IReadOnlyList<FrameworkElement> rows)
    {
        var children = panel.Children;
        var keep = rows.ToHashSet<UIElement>();
        for (int i = children.Count - 1; i >= 0; --i)
            if (!keep.Contains(children[i])) children.RemoveAt(i);
        for (int i = 0; i < rows.Count; i++)
        {
            if (i < children.Count && rows[i] == children[i]) continue;
            var target = rows[i];
            if (target.IsKeyboardFocusWithin)
            {
                while (i < children.Count && children[i] != target) children.RemoveAt(i);
            }
            else
            {
                if (children.Contains(target)) children.Remove(target);
                children.Insert(i, target);
            }
        }
    }

    internal static void ShowChart(Border slot, HistoryChart? chart, bool keepIndex = true)
    {
        var old = slot.Child as HistoryChart;
        if (old == chart) return;
        bool focused = old?.IsKeyboardFocused == true;
        int? index = old?.FocusedIndex;
        if (old != null) old.FocusChanged = null;
        slot.Child = chart;
        if (chart == null) return;
        if (keepIndex) chart.SetFocus(index);
        if (focused) chart.Focus();
    }
}

internal sealed class HistoryServiceChips : Grid
{
    private readonly StackPanel row = new() { Orientation = Orientation.Horizontal };
    private readonly ScrollViewer viewport;
    private readonly HistoryControls kit;
    private readonly string prefix;
    private readonly Action<string?> select;
    private readonly Dictionary<string, Button> buttons = new();
    private string? active;

    internal HistoryServiceChips(HistoryControls kit, string prefix, Action<string?> select, bool alignRight = false)
    {
        this.kit = kit;
        this.prefix = prefix;
        this.select = select;
        Height = 26;
        viewport = new ScrollViewer
        {
            Content = row, Focusable = false, Padding = new(0), HorizontalScrollBarVisibility = ScrollBarVisibility.Hidden,
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled, HorizontalAlignment = alignRight ? HorizontalAlignment.Right : HorizontalAlignment.Left
        };
        AutomationProperties.SetName(viewport, kit.Format.Labels.Text("service"));
        var back = kit.Arrow(false, () => viewport.ScrollToHorizontalOffset(viewport.HorizontalOffset - 120));
        var next = kit.Arrow(true, () => viewport.ScrollToHorizontalOffset(viewport.HorizontalOffset + 120));
        back.Width = next.Width = 22;
        back.Visibility = next.Visibility = Visibility.Collapsed;
        HistoryPageParts.Identify(back, prefix + ".previous");
        HistoryPageParts.Identify(next, prefix + ".next");
        ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        ColumnDefinitions.Add(new());
        ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        SetColumn(viewport, 1);
        SetColumn(next, 2);
        Children.Add(back);
        Children.Add(viewport);
        Children.Add(next);
        void Fit()
        {
            back.Visibility = next.Visibility = row.ActualWidth > ActualWidth + 1 ? Visibility.Visible : Visibility.Collapsed;
            RevealSelection();
        }
        SizeChanged += (_, _) => Fit();
        row.SizeChanged += (_, _) => Fit();
        viewport.SizeChanged += (_, _) => RevealSelection();
        viewport.PreviewMouseWheel += (_, e) =>
        {
            if (viewport.ScrollableWidth <= 0) return;
            viewport.ScrollToHorizontalOffset(viewport.HorizontalOffset - e.Delta);
            e.Handled = true;
        };
    }

    private void RevealSelection()
    {
        if (!buttons.TryGetValue(active ?? "", out var button) || !button.IsArrangeValid || viewport.ViewportWidth <= 0) return;
        double left = button.TranslatePoint(new Point(), row).X;
        double right = left + button.ActualWidth;
        if (left < viewport.HorizontalOffset) viewport.ScrollToHorizontalOffset(left);
        else if (right > viewport.HorizontalOffset + viewport.ViewportWidth)
            viewport.ScrollToHorizontalOffset(right - viewport.ViewportWidth);
    }

    internal void Update(IEnumerable<string> services, string? selected, Func<string, string> name, bool includeAll)
    {
        string[] ids = services.Distinct().ToArray();
        if (includeAll && selected != null && !ids.Contains(selected)) ids = [.. ids, selected];
        if (includeAll && ids.Length <= 1 && selected == null) ids = [];
        else if (includeAll) ids = ["", .. ids];
        Visibility = ids.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        List<FrameworkElement> items = [];
        foreach (string id in ids)
        {
            string? provider = id == "" ? null : id;
            var title = provider == null ? kit.Format.Labels.Text("all") : name(id);
            if (!buttons.TryGetValue(id, out var button))
            {
                button = kit.Chip(title, provider, false, () => select(provider));
                HistoryPageParts.Identify(button, prefix + "." + (provider ?? "all"));
                buttons.Add(id, button);
            }
            bool chosen = provider == selected;
            if (!Equals(button.Tag, (title, chosen)))
            {
                button.Tag = (title, chosen);
                var surface = (Border)button.Content;
                var label = surface.Child is Grid grid ? (TextBlock)grid.Children[1] : (TextBlock)surface.Child;
                label.Text = title;
                AutomationProperties.SetName(button, title);
                surface.SetResourceReference(Border.BorderBrushProperty, chosen ? "SettingsCardBorder" : "SettingsSeparator");
                if (chosen) surface.SetResourceReference(Border.BackgroundProperty, "SettingsSelectedFill");
                else surface.ClearValue(Border.BackgroundProperty);
                AutomationProperties.SetItemStatus(button, chosen ? kit.Format.Labels.Catalog.Text("main.panel.selected") : "");
            }
            button.Margin = new Thickness(items.Count == 0 ? 0 : 6, 0, 0, 0);
            items.Add(button);
        }
        foreach (string key in buttons.Keys.Except(ids).ToArray()) buttons.Remove(key);
        HistoryPageParts.ArrangeRows(row, items);
        if (active != selected)
        {
            active = selected;
            RevealSelection();
        }
    }
}
