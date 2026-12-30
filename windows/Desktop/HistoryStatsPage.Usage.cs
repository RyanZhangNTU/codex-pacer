using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media;
using static CodexPacer.Windows.HistoryControls;
using static CodexPacer.Windows.HistoryPageParts;

namespace CodexPacer.Windows;

internal sealed partial class HistoryStatsPage
{
    private static readonly string[] Metrics = ["tokens", "value", "quota", "time", "hit"];
    private string Metric => shown.Metric == "quota" && Overview.Quota.Length == 0 ? "tokens" : shown.Metric;
    private string AverageLabel => Labels.Text(Overview.Period == "year" ? "monthlyAverage" : "avg");
    private FrameworkElement usage = null!;
    private TextBlock comparison = null!, partial = null!;
    private ComboBox grouping = null!;
    private string[] groupings = [];
    private Border readout = null!, datePlot = null!, dateLegend = null!;
    private StackPanel heat = null!;
    private readonly Dictionary<string, Button> tiles = new();
    private readonly Dictionary<string, HistoryHeatMap> heatMaps = new();
    private HistoryStatsReply? plotted;
    private HistoryModelColors? plottedColors;
    private HistoryStatsQuery? plottedQuery;
    private Part[] parts = [];

    private static Viewbox Fit(FrameworkElement value, double height) => new()
    {
        Child = value, Height = height, Stretch = Stretch.Uniform, StretchDirection = StretchDirection.DownOnly,
        HorizontalAlignment = HorizontalAlignment.Left
    };

    private void BuildUsage()
    {
        tiles.Clear();
        heatMaps.Clear();
        plotted = null;
        plottedQuery = null;
        maps = [];
        parts = [];
        groupings = [];
        var numbers = new UniformGrid { Rows = 1, Columns = Metrics.Length, Margin = new(-12, 0, -12, 0) };
        foreach (string metric in Metrics)
        {
            var button = Flat(Prefix + "metric." + metric, () => Change(query with { Metric = metric }), double.NaN);
            button.Padding = new(9, 7, 9, 7);
            var cell = Selection(button, 10);
            cell.Margin = new(2, 0, 2, 0);
            numbers.Children.Add(cell);
            tiles.Add(metric, button);
        }
        comparison = Identify(Note(""), Prefix + "comparison");
        partial = Note(Labels.Text("partial"));
        readout = Identify(new Border(), Prefix + "readout");
        grouping = Identify(new ComboBox { VerticalAlignment = VerticalAlignment.Center }, Prefix + "grouping", Labels.Text("groupBy"));
        grouping.SelectionChanged += (_, _) =>
        {
            if (!updating && (uint)grouping.SelectedIndex < groupings.Length)
                Change(query with { Grouping = groupings[grouping.SelectedIndex] });
        };
        var controls = Row(8, 0, readout, grouping);
        controls.MinHeight = 26;
        controls.Margin = new(0, 2, 0, 0);
        datePlot = new();
        dateLegend = Identify(new Border(), Prefix + "legend");
        heat = new();
        usage = Section("usage", Card(numbers, controls, datePlot, dateLegend, heat), comparison, partial);
        usage.Visibility = Visibility.Collapsed;
        Body.Children.Add(usage);
    }

    private string MetricTitle(string metric) => metric != "quota" ? Labels.Text(metric) :
        Overview.Period == "week" ? Host.Ui.Text("overview.quota_used") : Labels.Text("quotaWeekly");

    private string? Difference(string metric, HistoryQuotaSeries[] summary)
    {
        if (metric == "quota")
        {
            var values = summary.Where(q => q.Previous != null).Select(q => Format.Percent(q.Previous)).ToArray();
            return values.Length == 0 ? null : Labels.Text("was", string.Join(" · ", values));
        }
        var series = Overview.Metric(metric);
        if (series?.Previous is not double previous) return null;
        return metric == "hit" ? Labels.Text("was", Format.Percent(previous)) : Format.Delta(series.Total, previous);
    }

    private void UpdateUsage(bool available)
    {
        usage.Visibility = available ? Visibility.Visible : Visibility.Collapsed;
        if (!available) return;
        var summary = HistoryQuotaSeries.Summary(Overview.Quota);
        bool compact = summary.Length > 2;
        string Percent(HistoryQuotaSeries q) => compact ? Format.WholePercent(q.Total) : Format.Percent(q.Total);
        var differences = Metrics.ToDictionary(key => key, key => Difference(key, summary));
        bool compares = differences.Values.Any(value => value != null);
        comparison.Text = compares ? Labels.Text("versus." + Overview.Period) : "";
        partial.Visibility = Overview.Usage?.Partial == true ? Visibility.Visible : Visibility.Collapsed;
        foreach (var (key, tile) in tiles)
        {
            double? amount = Overview.Metric(key)?.Total;
            bool quota = key == "quota" && Overview.Quota.Length != 0;
            tile.IsEnabled = key == "quota" ? quota : amount.HasValue;
            bool active = key == Metric && tile.IsEnabled;
            string name = MetricTitle(key);
            string value = quota ? string.Join(", ", summary.Select(q => data!.MeterName(q.Meter) + " " + Percent(q)))
                : Format.Metric(key, amount);
            string spoken = name + " " + value + (differences[key] is string diff ? ", " + diff : "");
            if (tile.Tag is ValueTuple<string, bool, bool> old && old == (spoken, active, compares) &&
                (!quota || summary.All(q => plotted?.GroupPlace(q.Meter) == data!.GroupPlace(q.Meter)))) continue;
            tile.Tag = (spoken, active, compares);
            Selected((Grid)tile.Parent, tile, active, Host.Ui);
            AutomationProperties.SetName(tile, spoken);
            var title = Text(name, 11.5, !active, active ? FontWeights.SemiBold : FontWeights.Normal);
            FrameworkElement number = Value(value, 20);
            if (quota)
            {
                var line = new StackPanel { Orientation = Orientation.Horizontal };
                foreach (var q in summary)
                {
                    var dot = Mark(HistoryPalette.Quota(data!, q.Meter));
                    if (compact) dot.Width = dot.Height = 6.5;
                    var part = Row(4, -1, dot, Value(Percent(q), compact ? 13 : summary.Length == 2 ? 16 : 20));
                    if (line.Children.Count > 0) part.Margin = new(compact ? 7 : 9, 0, 0, 0);
                    line.Children.Add(part);
                }
                number = line;
            }
            var content = Stack(3, Fit(title, 15), Fit(number, 24));
            if (compares) content.Children.Add(new Border { Margin = new(0, 3, 0, 0), Child = Fit(Note(differences[key] ?? " "), 15) });
            tile.Content = content;
        }

        string[] options = Metric switch
        {
            "quota" or "hit" => [],
            "time" => ["service", "model", "project", "source"],
            _ => ["service", "type", "model", "project", "source", "agent"]
        };
        if (Host.HideProjects) options = options.Where(g => g != "project").ToArray();
        string group = options.Contains(shown.Grouping) ? shown.Grouping : "service";
        bool hourly = shown.Axis == "hour";
        updating = true;
        try
        {
            if (!groupings.SequenceEqual(options))
            {
                groupings = options;
                grouping.ItemsSource = options.Select(g => Labels.Text("by." + g)).ToArray();
            }
            grouping.SelectedIndex = Array.IndexOf(options, group);
            grouping.Visibility = hourly || options.Length < 2 ? Visibility.Collapsed : Visibility.Visible;
        }
        finally { updating = false; }

        var before = plotted?.Overview;
        bool sameAxis = before != null && before.Period == Overview.Period && before.Bins.SequenceEqual(Overview.Bins)
            && new HistoryStatsAxis(before, Format).Current == axis.Current && plottedQuery == shown &&
            (Metric != "quota" || Overview.Quota.All(q => plotted?.GroupPlace(q.Meter) == data!.GroupPlace(q.Meter)));
        plottedQuery = shown;
        plotted = data;
        datePlot.Visibility = hourly ? Visibility.Collapsed : Visibility.Visible;
        heat.Visibility = hourly ? Visibility.Visible : Visibility.Collapsed;
        if (hourly)
        {
            dateLegend.Visibility = Visibility.Collapsed;
            if (datePlot.Child is HistoryChart previous) previous.FocusChanged = null;
            datePlot.Child = dateLegend.Child = null;
            UpdateHours(sameAxis);
        }
        else
        {
            heat.Children.Clear();
            heatMaps.Clear();
            UpdateDays(group, sameAxis && (group != "model" || plottedColors == colors));
            plottedColors = colors;
        }
    }

    private sealed record Part(string Name, HistoryInk Ink, double?[] Values, double Total, string Column = "",
        HistoryGroup? Key = null, string? Short = null);

    private static string Column(HistoryMeter meter) => meter.Group == null ? meter.Provider : meter.Provider + "/" + meter.Group;

    private string PartName(HistoryGroup g) => g.Kind switch
    {
        "service" => g.Provider == null ? "—" : ProviderName(g.Provider),
        "read" or "input" or "output" => Labels.Text(g.Kind),
        "model" => g.Name ?? g.Model ?? "—",
        "project" when !Host.HideProjects && g.Name != null => choices.Project(g.Name, g.Host),
        "local" => Labels.Text("onDevice"),
        "collaboration" => Labels.Text("viaClaude"),
        "machine" => !Host.HideProjects && g.Host != null ? choices.Source(new("machine", g.Host)) ?? Labels.Text("remote") : Labels.Text("remote"),
        "main" => Labels.Text("mainAgent"),
        "subagent" => Labels.Text("subagents"),
        "other" => Labels.Text("otherGroup"),
        _ => Labels.Text("unknown")
    };

    private IEnumerable<Part> Parts(string group, double scale)
    {
        if (Metric == "quota")
        {
            bool paired = Overview.Quota.All(q => q.Undivided == null && q.Local.HasValue);
            foreach (var q in Overview.Quota)
            {
                string name = data!.MeterName(q.Meter), column = Column(q.Meter);
                var ink = HistoryPalette.Quota(data!, q.Meter);
                double divided = (q.Total ?? 0) - (q.Undivided ?? 0);
                if (q.Local is not double local || divided <= 0)
                {
                    yield return new(name, ink, q.Values, q.Total ?? 0, column);
                    continue;
                }
                var rest = q.Locals.Select((v, i) => v == null ? (double?)null :
                    Math.Max(0, (q.Values.ElementAtOrDefault(i) ?? 0) - (q.UndividedValues?.ElementAtOrDefault(i) ?? 0) - v.Value)).ToArray();
                yield return new(name + " · " + Labels.Text("local"), ink, q.Locals, local, column);
                yield return new(name + " · " + Labels.Text("other"), p => HistoryPalette.Fade(ink(p), .42),
                    rest, Math.Max(0, divided - local), column, Short: paired ? Labels.Text("other") : null);
                if (q.Undivided is double amount && amount > 0 && q.UndividedValues is { } values)
                    yield return new(name, ink, values, amount, column);
            }
            yield break;
        }
        int index = 0;
        foreach (var series in Overview.Metric(Metric)?.Groups.GetValueOrDefault(group) ?? [])
        {
            var g = series.Group;
            var color = HistoryPalette.Group(g, index, colors);
            if (g.Kind is "project" or "local" or "collaboration" or "machine" or "main" or "subagent") index++;
            yield return new(PartName(g), color, series.Values.Select(v => (double?)(v / scale)).ToArray(),
                series.Total / scale, Metric == "hit" ? g.Provider ?? "" : "", g);
        }
    }

    private bool Additive => Metric is "time" or "tokens" or "value";
    private string FormatReading(double v) => Metric == "time" ? Format.Duration((long)Math.Round(v * 3_600_000, MidpointRounding.AwayFromZero))
        : Format.Metric(Metric, v);

    private void UpdateDays(string group, bool sameAxis)
    {
        double scale = Metric == "time" ? 3_600_000 : 1;
        var values = (Overview.Metric(Metric)?.Values ?? []).Select(v => v / scale).ToArray();
        double? mean = Additive ? values.Average() : null;
        var rows = Parts(group, scale).ToArray();
        bool same = sameAxis && datePlot.Child is HistoryColumns prior && mean == prior.Average && rows.Length == parts.Length &&
            rows.Zip(parts).All(x => x.First.Name == x.Second.Name && x.First.Column == x.Second.Column &&
                x.First.Key == x.Second.Key && x.First.Short == x.Second.Short && x.First.Values.SequenceEqual(x.Second.Values));
        parts = rows;
        var bars = rows.SelectMany(r => r.Values.Select((v, i) => new HistoryBar(i, r.Name, r.Ink, v ?? 0, r.Column))).ToArray();
        if (!bars.Any(b => b.Value > 0))
        {
            if (datePlot.Child is HistoryChart previous) previous.FocusChanged = null;
            dateLegend.Visibility = Visibility.Collapsed;
            dateLegend.Child = null;
            readout.Child = Readout(" ");
            datePlot.Child = new Border { Height = 120, Child = Note(Labels.Text(Metric == "quota" ? "noQuota" : "empty")),
                HorizontalAlignment = HorizontalAlignment.Center };
            return;
        }
        dateLegend.Visibility = Visibility.Visible;
        if (!same)
        {
            dateLegend.Child = Legend(rows.Select(r => new HistoryLegendEntry(r.Short ?? r.Name, r.Ink, null, r.Name)),
                Metric == "quota" ? 300 : group == "project" ? 200 : 150);
            double[] ticks = Metric == "hit" ? [0, 25, 50, 75, 100] :
                HistoryScale.Ticks(Math.Max(HistoryColumns.Maximum(bars), mean ?? 0), hours: Metric == "time");
            var plot = new HistoryColumns(Format, MetricTitle(Metric), axis.Labels, bars, ticks, v => Format.Tick(Metric, v), 184)
            {
                Labeled = axis.Labeled, Current = axis.Current, Average = mean, ValueLabel = FormatReading, Pick = OpenBin
            };
            ShowChart(datePlot, Identify(plot, Prefix + "days"), sameAxis);
        }
        void FocusDay(int? index)
        {
            readout.Child = index is int i && i < axis.Titles.Length
                ? Readout(axis.Titles[i], values.ElementAtOrDefault(i) is double v ? FormatReading(v) : null)
                : mean is double average ? Readout(AverageLabel, FormatReading(average), dashed: true) : Readout(" ");
            var legend = (HistoryLegendGrid)dateLegend.Child;
            for (int j = 0; j < rows.Length; j++)
            {
                var label = (TextBlock)((Grid)legend.Children[j]).Children[2];
                var value = index is int bin ? rows[j].Values.ElementAtOrDefault(bin) : rows[j].Total;
                bool missing = value == null || index != null && value <= 0 && Additive;
                label.Text = missing ? "—" : FormatReading(value.GetValueOrDefault());
                label.SetResourceReference(TextBlock.ForegroundProperty, missing ? "SettingsSecondary" : "SettingsPrimary");
            }
        }
        var chart = (HistoryColumns)datePlot.Child;
        chart.FocusChanged = FocusDay;
        FocusDay(chart.FocusedIndex);
    }

    private sealed record Map(string Id, string? Name, double?[] Values, HistoryInk Tint);
    private Map[] maps = [];

    private void UpdateHours(bool sameAxis)
    {
        Map[] nextMaps = Metric == "quota"
            ? Overview.Quota.Select(q => new Map(Column(q.Meter), data!.MeterName(q.Meter),
                q.Heat, HistoryPalette.Quota(data!, q.Meter))).ToArray()
            : [new("all", null, Overview.Metric(Metric)?.Heat ?? [], p => p.Amount)];
        if (sameAxis && nextMaps.Length == maps.Length && nextMaps.Zip(maps).All(x =>
            x.First.Id == x.Second.Id && x.First.Name == x.Second.Name && x.First.Values.SequenceEqual(x.Second.Values))) return;
        maps = nextMaps;
        var rows = HistoryHeatMap.Rows(Overview, Format);
        var focused = heatMaps.FirstOrDefault(pair => pair.Value.IsKeyboardFocused);
        var slot = sameAxis ? heatMaps.Values.FirstOrDefault()?.FocusedIndex : null;
        heat.Children.Clear();
        heatMaps.Clear();
        foreach (var map in maps)
        {
            var chart = Identify(new HistoryHeatMap(Format, rows, map.Values, map.Tint, v => Format.Metric(Metric, v)),
                Prefix + "hours." + map.Id, (map.Name == null ? "" : map.Name + " · ") + MetricTitle(Metric) + " · " + Labels.Text("hour"));
            chart.Pick = i => OpenTasks(Span, slot: i);
            chart.FocusChanged = FocusHour;
            var block = map.Name == null ? Stack(0, chart) : Stack(6, LegendItem(map.Name, map.Tint), chart);
            if (heat.Children.Count > 0) block.Margin = new(0, 12, 0, 0);
            heat.Children.Add(block);
            heatMaps[map.Id] = chart;
        }
        var scale = kit.ShadeScale(HistoryHeatMap.Shades(maps.FirstOrDefault()?.Tint ?? (p => p.Amount)));
        scale.HorizontalAlignment = HorizontalAlignment.Right;
        scale.Margin = new(0, 12, 0, 0);
        heat.Children.Add(scale);
        FocusHour(slot);
        if (focused.Value != null && heatMaps.TryGetValue(focused.Key, out var replacement)) replacement.Focus();
    }

    private bool syncing;
    private void FocusHour(int? slot)
    {
        if (syncing) return;
        syncing = true;
        try
        {
            foreach (var item in heatMaps.Values) item.SetFocus(slot);
            if (slot is int i)
            {
                string[] names = maps.Select(m => m.Values.ElementAtOrDefault(i)).OfType<double>().Select(v => Format.Metric(Metric, v)).ToArray();
                readout.Child = Readout(Format.SlotLabel(i), names.Length == 0 ? "—" : string.Join(" · ", names));
            }
            else if ((Additive || Metric == "quota") && maps.Length == 1 && maps[0].Values.Max() is double most && most > 0)
            {
                int top = Array.IndexOf(maps[0].Values, (double?)most);
                readout.Child = Readout(Labels.Text("busiestHour"), Format.SlotLabel(top), Format.Metric(Metric, most));
            }
            else readout.Child = Readout(" ");
        }
        finally { syncing = false; }
    }
}
