using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using static CodexPacer.Windows.HistoryControls;
using static CodexPacer.Windows.HistoryPageParts;

namespace CodexPacer.Windows;

internal sealed partial class HistoryStatsPage
{
    private Grid habits = null!;
    private Border activityPlot = null!, activityTitle = null!, context = null!;
    private FrameworkElement activityScale = null!;
    private HistoryActivity? activity;
    private bool together;
    private (string Name, string Value)[] facts = [];

    private void BuildHabits()
    {
        activity = null;
        facts = [];
        activityPlot = new() { VerticalAlignment = VerticalAlignment.Center };
        activityScale = kit.ShadeScale(HistoryActivityGrid.Shades);
        activityTitle = new() { Child = activityScale };
        var section = kit.Section(Labels.Text("activity"), Surface(activityPlot, new(18, 16, 18, 16)),
            trailing: activityTitle, info: Labels.Text("activityNote"), id: Prefix + "activity");
        context = new();
        habits = new Grid { Margin = new(0, 22, 0, 0), Visibility = Visibility.Collapsed };
        habits.ColumnDefinitions.Add(new());
        habits.ColumnDefinitions.Add(new());
        habits.RowDefinitions.Add(new() { Height = GridLength.Auto });
        habits.RowDefinitions.Add(new() { Height = GridLength.Auto });
        habits.Children.Add(FillSection(section));
        habits.Children.Add(context);
        Body.Children.Add(habits);
    }

    // Both cards fill the same row when the calendar fits beside the cache.
    private static DockPanel FillSection(StackPanel section)
    {
        var panel = new DockPanel();
        while (section.Children.Count > 0)
        {
            var child = section.Children[0];
            section.Children.RemoveAt(0);
            DockPanel.SetDock(child, Dock.Top);
            panel.Children.Add(child);
        }
        return panel;
    }

    private IEnumerable<(string Name, string Value)> Facts()
    {
        double savings = Overview.Savings.Sum(s => s.Saved);
        if (savings > 0) yield return (Labels.Text("saved"), Labels.Text("estimate", Format.Dollars(savings)));
        if (Overview.Cache is not { } cache) yield break;
        yield return (Labels.Text("compaction"), Format.Count(cache.Automatic));
        if (!Host.HideProjects && cache.TopProject != null && cache.TopCount is int count)
            yield return (Labels.Text("most"), choices.Project(cache.TopProject, cache.TopHost) + " · " + Format.Count(count));
        yield return (Labels.Text("rewrites"), Format.Count(cache.Rewrites));
        foreach (var row in cache.Extra)
            yield return (data!.MeterName(new(row.Provider, row.Group)) + " · " + Labels.Text(row.Cost == null ? "extra" : "extraCost"),
                Labels.Text("estimate", row.Cost is double cost ? Format.Money(cost, row.Usd != null ? "$" : EngineWallet.DefaultSymbol) : Format.Percent(row.Points)));
    }

    private void UpdateHabits()
    {
        var lines = Facts().ToArray();
        var current = Overview.Activity;
        bool pair = lines.Length > 0 && HistoryActivityGrid.Weeks(current) <= 20;
        habits.Visibility = Visibility.Visible;
        var section = (DockPanel)habits.Children[0];
        Grid.SetColumnSpan(section, pair ? 1 : 2);
        section.Margin = pair ? new(0, 0, 8, 0) : default;
        Grid.SetColumn(context, pair ? 1 : 0);
        Grid.SetColumnSpan(context, pair ? 1 : 2);
        Grid.SetRow(context, pair ? 0 : 1);
        context.Margin = pair ? new(8, 0, 0, 0) : new(0, 22, 0, 0);
        context.Visibility = lines.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        if (!facts.SequenceEqual(lines))
        {
            facts = lines;
            var content = lines.Select(line =>
            {
                var value = Text(line.Value);
                value.TextAlignment = TextAlignment.Right;
                value.MinWidth = 76;
                return Row(12, 1, Text(line.Name, 12.5, true), value);
            }).ToArray();
            context.Child = Identify(FillSection(kit.Section(Labels.Text("cache"), Card(content))), Prefix + "cache");
        }
        if (activity != null && pair == together && current.Start == activity.Start && current.ActiveDays == activity.ActiveDays &&
            current.Days.SequenceEqual(activity.Days) && (current.Highlight ?? []).SequenceEqual(activity.Highlight ?? [])) return;
        activity = current;
        together = pair;
        var chart = Identify(new HistoryActivityGrid(Format, current, pair), Prefix + "activity");
        chart.Pick = i => OpenTasks(HistoryTaskRange.Day(chart.DateAt(i)));
        activityTitle.Child = activityScale;
        chart.FocusChanged = i => activityTitle.Child = i == null ? activityScale : Note(chart.AccessibleValue);
        ShowChart(activityPlot, chart);
    }

    private sealed class SpendView
    {
        internal required FrameworkElement Section;
        internal required Border Plot;
        internal required Border Summary;
        internal required Border Highest;
        internal required TextBlock Caption;
        internal HistorySpend? Previous;
        internal string[] Labels = [];
        internal int? Current;
    }
    private readonly Dictionary<string, SpendView> spends = new();

    private void UpdateSpending()
    {
        List<FrameworkElement> rows = [];
        foreach (var spend in Overview.Spending)
        {
            string id = Prefix + "spend." + spend.Provider;
            if (!spends.TryGetValue(spend.Provider, out var view))
            {
                var plot = new Border();
                var summary = new Border();
                var highest = new Border();
                var caption = Note("");
                var section = kit.Section(Labels.Text("cost"), Card(summary, plot, highest), caption: caption);
                section.Margin = new(0, 22, 0, 0);
                view = new() { Section = Identify(section, id), Plot = plot, Summary = summary, Highest = highest, Caption = caption };
                spends[spend.Provider] = view;
            }
            rows.Add(view.Section);
            string provider = ProviderName(spend.Provider);
            string captionText = provider + (spend.Partial ? " · " + Labels.Text("partial") : "");
            if (view.Previous is { } last && (last with { Values = spend.Values }) == spend && last.Values.SequenceEqual(spend.Values) &&
                axis.Labels.SequenceEqual(view.Labels) && view.Current == axis.Current && view.Caption.Text == captionText) continue;
            view.Previous = spend;
            view.Current = axis.Current;
            view.Labels = axis.Labels;
            view.Caption.Text = captionText;
            string Amount(double value) => spend.Unit switch
            {
                "cny" => Format.Money(value),
                "usd" => Format.Money(value, "$"),
                _ => Format.Number(value, 2) + " " + Labels.Text("credits")
            };
            HistoryInk ink = p => p.Service(spend.Provider);
            var bars = spend.Values.Select((v, i) => new HistoryBar(i, provider, ink, v ?? 0)).ToArray();
            var ticks = HistoryScale.Ticks(Math.Max(HistoryColumns.Maximum(bars), spend.Average ?? 0));
            int decimals = HistoryScale.Decimals(ticks);
            var chart = new HistoryColumns(Format, Labels.Text("cost") + " · " + provider, axis.Labels, bars,
                ticks, v => Format.Number(v, decimals), 120)
            {
                Pick = OpenBin, Average = spend.Average, ValueLabel = Amount, Labeled = axis.Labeled, Current = axis.Current
            };
            var info = new Border();
            string delta = Format.Delta(spend.Total, spend.Previous) is string diff ? Labels.Text("comparison." + Overview.Period) + " " + diff : "";
            view.Summary.Child = Row(8, 1, Value(Amount(spend.Total), 20), Note(delta), info);
            void Update(int? index)
            {
                info.Child = index is int i && i < axis.Titles.Length ?
                    Readout(axis.Titles[i], spend.Values.ElementAtOrDefault(i) is double v ? Amount(v) : "—") :
                    spend.Average is double avg ? Readout(AverageLabel, Amount(avg), dashed: true) : null;
            }
            chart.FocusChanged = Update;
            Update(null);
            ShowChart(view.Plot, Identify(chart, id + ".days"));
            bool year = Overview.Period == "year";
            view.Highest.Child = spend.HighestAt is long day && spend.Values.Max() is double maximum ?
                kit.Line(year ? "highestMonth" : "highest", Format.Label(day, year ? "MMMM" : "MMMd") + " · " + Amount(maximum)) : null;
            view.Highest.Visibility = view.Highest.Child == null ? Visibility.Collapsed : Visibility.Visible;
        }
        foreach (var key in spends.Keys.Except(Overview.Spending.Select(s => s.Provider)).ToArray()) spends.Remove(key);
        ArrangeRows(spending, rows);
    }
}
