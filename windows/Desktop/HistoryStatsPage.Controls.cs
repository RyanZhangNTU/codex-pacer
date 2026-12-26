using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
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
