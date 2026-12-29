using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Documents;
using static CodexPacer.Windows.HistoryControls;
using static CodexPacer.Windows.HistoryPageParts;

namespace CodexPacer.Windows;

internal sealed partial class HistoryStatsPage
{
    private const double TableFont = HistoryTaskTable.FontSize;
    private FrameworkElement models = null!, projects = null!;
    private Border modelReadout = null!, rangePlot = null!, rangeLegend = null!, projectHeader = null!;
    private StackPanel modelTable = null!, projectTable = null!;
    private Button showAll = null!;
    private Border showAllDivider = null!;
    private readonly record struct ModelKey(string Provider, string Model, HistorySpeed Mode);
    private ModelKey? chosen;
    private string measure = "speed";
    private bool expanded;
    private readonly Dictionary<ModelKey, (Grid Row, Button Pick, Button Open)> modelRows = new();
    private readonly Dictionary<HistoryFolder, (Button Button, Border Divider)> projectRows = new();
    private HistoryBand?[] bands = [];
    private string[] rangeLabels = [];
    private HistoryModelColors? rangeColors;
    private (ModelKey Choice, string Measure, string Axis, int? Today, double? Before)? rangeKey;

    private void BuildModels()
    {
        chosen = null;
        measure = "speed";
        rangeKey = null;
        modelRows.Clear();
        var options = Options("measure", Labels.Text("models"), [("speed", "speed"), ("ttft", "ttft")], measure, value =>
        {
            measure = value;
            UpdateModels();
        });
        modelReadout = Identify(new Border { Height = 26 }, Prefix + "model.readout");
        rangePlot = new();
        rangeLegend = new();
        modelTable = new() { Margin = new(-10, 4, -10, 0) };
        var header = ModelCells(null, 0);
        header.Margin = new(10, 0, 26, 5);
        modelTable.Children.Add(header);
        models = Section("models", Card(modelReadout, rangePlot, rangeLegend, modelTable), options);
        models.Visibility = Visibility.Collapsed;
        Body.Children.Add(models);
    }

    private static TextBlock Cell(string label, double width, bool secondary = false)
    {
        var cell = Text(label, TableFont, secondary);
        cell.Width = width;
        cell.TextAlignment = TextAlignment.Right;
        return cell;
    }

    private Grid ModelCells(HistoryModelStat? m, double top)
    {
        FrameworkElement name, speed;
        if (m == null)
        {
            name = Text(Labels.Text("model"), TableFont, true);
            speed = Text(Labels.Text("speed"), TableFont, true);
            speed.Width = 166;
        }
        else
        {
            var color = colors.Color(m.Provider, m.Model);
            var dot = Mark(color);
            dot.Width = dot.Height = 8;
            var label = Text(m.Name, 12.5);
            SpeedMark.Append(label, m.SpeedMode, Host.Ui, spoken: true, after: color);
            name = Row(7, 1, dot, label);
            var bar = new HistoryRangeBar(Format, Labels.Text("speed"), m.Speed, top, color)
            {
                Width = 96, Focusable = false, IsHitTestVisible = false, VerticalAlignment = VerticalAlignment.Center
            };
            speed = Row(8, -1, bar, Cell(Format.Rate(m.Speed?.Median), 62));
        }
        speed.Margin = new(10, 0, 0, 0);
        return Row(10, 0, name,
            Cell(m == null ? Labels.Text("tokens") : Format.TokensCell(m.Usage.Tokens.Total), 62, m == null),
            Cell(m == null ? Labels.Text("value") : Format.Dollars(m.Usage.ApiDollars), 78, m == null), speed,
            Cell(m == null ? Labels.Text("ttft") : Format.SecondsCell(m.Ttft?.Median), 60, m == null));
    }

    private IEnumerable<HistoryModelStat> VisibleModels => Overview.Models.Take(10);
    private static ModelKey Choice(HistoryModelStat m) => new(m.Provider, m.Model, m.SpeedMode);
    private string SpokenModel(HistoryModelStat m) => m.SpeedMode.Name(Host.Ui) is string mode ? m.Name + " " + mode : m.Name;
    private HistoryBand? Overall(HistoryModelStat m) => measure == "speed" ? m.Speed : m.Ttft;

    private void UpdateModels()
    {
        if (!Overview.Models.Any(m => m.Usage.Tokens.Total > 0 || m.Speed != null || m.Ttft != null))
        {
            models.Visibility = Visibility.Collapsed;
            return;
        }
        models.Visibility = Visibility.Visible;
        var visibleModels = VisibleModels.ToArray();
        var model = visibleModels.FirstOrDefault(m => Choice(m) == chosen) ??
            visibleModels.FirstOrDefault(m => Overall(m) != null) ?? visibleModels[0];
        double top = HistoryScale.Ticks(visibleModels.Select(m => m.Speed?.High ?? 0).Max())[^1];
        var keys = visibleModels.Select(Choice).ToHashSet();
        foreach (var stale in modelRows.Keys.Except(keys).ToArray()) modelRows.Remove(stale);
        List<FrameworkElement> rows = [(FrameworkElement)modelTable.Children[0]];
        foreach (var m in visibleModels)
        {
            var key = Choice(m);
            string id = Prefix + "model." + key.Provider + "." + key.Model;
            if (key.Mode.Bolts() > 0) id += "." + key.Mode.ToString().ToLowerInvariant();
            if (!modelRows.TryGetValue(key, out var row))
            {
                var pick = Flat(id, () =>
                {
                    chosen = key;
                    (rangePlot.Child as HistoryRangeChart)?.SetFocus(null);
                    UpdateModels();
                }, 34);
                pick.Padding = new(9, 0, 0, 0);
                var open = Flat(id + ".open", () => OpenTasks(Span, model: key), 34);
                open.Content = Glyph("chevron.right", 11);
                open.Width = 26;
                row = (Selection(Row(0, 0, pick, open), 8), pick, open);
                modelRows[key] = row;
            }
            string spoken = string.Join(", ", SpokenModel(m), Labels.Text("tokens") + " " + Format.TokensCell(m.Usage.Tokens.Total),
                Labels.Text("value") + " " + Format.Dollars(m.Usage.ApiDollars), Labels.Text("speed") + " " + Format.Rate(m.Speed?.Median),
                Labels.Text("ttft") + " " + Format.SecondsCell(m.Ttft?.Median));
            if (row.Pick.Tag is not ValueTuple<string, HistoryBand?, double, HistoryModelColors> state ||
                state.Item1 != spoken || state.Item2 != m.Speed || state.Item3 != top || state.Item4 != colors)
            {
                row.Pick.Content = ModelCells(m, top);
                row.Pick.Tag = (spoken, m.Speed, top, colors);
                AutomationProperties.SetName(row.Pick, spoken);
                AutomationProperties.SetName(row.Open, Labels.Text("openTasks") + " " + SpokenModel(m));
            }
            Selected(row.Row, row.Pick, key == Choice(model), Host.Ui);
            rows.Add(row.Row);
        }
        ArrangeRows(modelTable, rows);
        UpdateRange(model);
    }

    private string BandValue(double v) => measure == "ttft" ? Format.SecondsCell(v) : Format.Rate(v);
    private string Most(HistoryBand band) => Labels.Text("mostIn", Labels.Text("range",
        measure == "ttft" ? Format.Number(band.Low / 1000, 1) : Format.Number(band.Low), BandValue(band.High)));

    private string? SpeedChange(HistoryModelStat model)
    {
        if (measure != "speed" || model.Speed == null || model.Previous is not { Median: > 0 } before) return null;
        double diff = model.Speed.Median / before.Median - 1;
        string other = Labels.Text("compare." + Overview.Period);
        return Math.Abs(diff) < .03 ? Labels.Text("sameAs", other) : Labels.Text(diff > 0 ? "fasterThan" : "slowerThan",
            Format.Percent(Math.Round(Math.Abs(diff) * 100, MidpointRounding.AwayFromZero)), other);
    }

    private void UpdateRange(HistoryModelStat model)
    {
        bool hours = shown.Axis == "hour";
        var values = measure == "speed" ? hours ? model.ByHour : model.ByDate : hours ? model.TtftByHour : model.TtftByDate;
        string[] labels = hours ? Enumerable.Range(0, 24).Select(i => FormattableString.Invariant($"{i:00}")).ToArray() : axis.Labels;
        var color = colors.Color(model.Provider, model.Model);
        double? reference = !hours && measure == "speed" ? model.Previous?.Median : null;
        string chartName = SpokenModel(model) + " · " + Labels.Text(measure);
        var key = (Choice(model), measure, shown.Axis, hours ? null : axis.Current, reference);
        if (rangeKey != key || !values.SequenceEqual(bands) || !labels.SequenceEqual(rangeLabels) || rangeColors != colors)
        {
            bool preserve = rangeKey?.Choice == Choice(model) && rangeKey?.Axis == shown.Axis;
            rangeKey = key;
            bands = values;
            rangeLabels = labels;
            rangeColors = colors;
            if (values.Any(b => b != null))
            {
                var chart = new HistoryRangeChart(Format, chartName, labels, values, color,
                    v => v == 0 ? "0" : measure == "ttft" ? Format.Seconds(v) : Format.Rate(v),
                    sample => BandValue(sample.Median) + ", " + Most(sample), reference)
                {
                    Current = hours ? null : axis.Current,
                    Labeled = hours ? Enumerable.Range(0, 8).Select(i => 3 * i).ToHashSet() : axis.Labeled
                };
                ShowChart(rangePlot, Identify(chart, Prefix + "range"), preserve);
                var band = Mark(p => HistoryPalette.Fade(color(p), .32), HistoryMark.Square);
                band.Width = 7;
                band.Height = 13;
                rangeLegend.Visibility = Visibility.Visible;
                rangeLegend.Child = Row(16, 2, LegendItem(Labels.Text("rateMedian"), color), Row(5, 1, band, Note(Labels.Text("bandNote"))),
                    reference is double before ? Readout(Labels.Text("before." + Overview.Period), note: BandValue(before), dashed: true) : new Border());
            }
            else
            {
                rangeLegend.Visibility = Visibility.Collapsed;
                rangePlot.Child = new Border { Height = 90, HorizontalAlignment = HorizontalAlignment.Center, Child = Note(Labels.Text("noSpeed")) };
            }
        }

        void Update(int? focus)
        {
            var reading = focus is int i ? values.ElementAtOrDefault(i) : Overall(model);
            string note = Labels.Text("noSpeed");
            if (reading != null)
            {
                var count = reading.Samples == 1 ? Labels.Text("singleRequest") : Labels.Text("requestCount", Format.Count(reading.Samples));
                note = Most(reading) + " · " + count;
                if (focus == null && SpeedChange(model) is string change) note += " · " + change;
            }
            string title = focus is not int index ? "" : hours ? FormattableString.Invariant($"{index:00}:00–{index + 1:00}:00") :
                axis.Titles.ElementAtOrDefault(index) ?? "";
            var dot = Mark(color);
            dot.Height = dot.Width = 9;
            var name = Value(model.Name, 13);
            SpeedMark.Append(name, model.SpeedMode, Host.Ui, after: color);
            name.MaxWidth = 178;
            modelReadout.Child = Row(9, 2, Row(7, 1, dot, name), Value(reading == null ? "—" : BandValue(reading.Median), 20),
                Note(note), Text(title, 12, true));
            if (rangePlot.Child is HistoryRangeChart plot) AutomationProperties.SetHelpText(plot, note);
        }
        if (rangePlot.Child is HistoryRangeChart current)
        {
            AutomationProperties.SetName(current, chartName);
            current.FocusChanged = Update;
            Update(current.FocusedIndex);
        }
        else Update(null);
    }

    private void BuildProjects()
    {
        projectRows.Clear();
        expanded = false;
        showAllDivider = RowDivider(HistoryTaskTable.Inset);
        showAll = Identify(new Button { Height = 36, Margin = new(HistoryTaskTable.Inset, 0, 0, 0),
            HorizontalAlignment = HorizontalAlignment.Left }, Prefix + "projects.all");
        showAll.SetResourceReference(StyleProperty, "SettingsLink");
        showAll.Click += (_, _) =>
        {
            bool focus = showAll.IsKeyboardFocused;
            expanded = true;
            UpdateProjects();
            if (focus) projectTable.Children.OfType<Button>().ElementAtOrDefault(8)?.Focus();
        };
        projectTable = new();
        projectHeader = new() { Margin = new(0, 0, HistoryTaskTable.Inset - 4, 0) };
        projects = Section("projects", Surface(projectTable), projectHeader);
        projects.Visibility = Visibility.Collapsed;
        projects.SizeChanged += (_, e) =>
        {
            if (data != null && (e.PreviousSize.Width < 640) != (e.NewSize.Width < 640)) UpdateProjects();
        };
        Body.Children.Add(projects);
    }

    private double Score(HistoryProjectStat p) => Metric switch
    {
        "tokens" => p.Usage.Tokens.Total, "value" => p.Usage.ApiDollars ?? 0, "time" => p.Usage.RunningMS,
        "hit" => p.Usage.Tokens.HitPercent ?? -1, _ => p.Services.Sum(s => s.Usage.EstimatedPoints ?? 0)
    };

    private void UpdateProjects()
    {
        if (Host.HideProjects || Overview.Projects.Length == 0)
        {
            projects.Visibility = Visibility.Collapsed;
            return;
        }
        projects.Visibility = Visibility.Visible;
        var all = Overview.Projects.OrderByDescending(Score).ThenBy(p => p.Project, StringComparer.Ordinal)
            .ThenBy(p => p.Host ?? "", StringComparer.Ordinal).ToArray();
        // The most shares one row shows; the quota column makes room for them. Inter needs more of it than the Mac's font.
        int shares = all.Max(p => p.Services.Count(s => s.Usage.EstimatedPoints != null));
        bool meter = projects.ActualWidth >= 640 && Metric != "hit";
        // In a narrow window cache hits take the place of the task time, so project names stay readable.
        bool tight = projects.ActualWidth < 640 && Metric == "hit";
        double peak = Metric == "hit" ? 100 : all.Max(Score);
        var columns = Metrics.Where(k => k switch { "quota" => shares > 0, "hit" => Metric == "hit", "time" => !tight, _ => true }).ToArray();
        double WidthOf(string key) => key switch { "tokens" => 58, "quota" => shares > 2 ? 170 : shares > 1 ? 112 : 92, "time" => 84, _ => 62 };
        string Title(string key) => key switch { "quota" => Host.Ui.Text("overview.quota_used"), "hit" => Labels.Text("column.hit"), _ => Labels.Text(key) };
        if (!Equals(projectHeader.Tag, (Metric, shares, tight)))
        {
            projectHeader.Tag = (Metric, shares, tight);
            projectHeader.Child = Row(10, -1, columns.Select(k =>
            {
                var title = Cell(Title(k), WidthOf(k), k != Metric);
                title.FontSize = 11.5;
                return title;
            }).ToArray());
        }

        List<FrameworkElement> rows = [];
        var keep = new HashSet<HistoryFolder>();
        int count = expanded ? all.Length : Math.Min(8, all.Length);
        for (int i = 0; i < count; i++)
        {
            var p = all[i];
            var key = new HistoryFolder(p.Project, p.Host);
            keep.Add(key);
            if (!projectRows.TryGetValue(key, out var entry))
            {
                var button = Flat("", () => OpenTasks(Span, folder: key), 36);
                button.Padding = new(HistoryTaskTable.Inset - 1, 0, HistoryTaskTable.Inset - 1, 0);
                entry = (button, RowDivider(HistoryTaskTable.Inset));
                projectRows.Add(key, entry);
            }
            string name = choices.Project(p.Project, p.Host);
            if (i > 0) rows.Add(entry.Divider);
            rows.Add(entry.Button);
            Identify(entry.Button, Prefix + "project." + i);
            string names = string.Join(", ", p.Services.Select(s => ProviderName(s.Provider)));
            var layout = (name, names, Metric, meter, tight, shares, peak, p.Usage);
            if (entry.Button.Tag is ProjectContent previous && previous.Layout == layout && previous.Services.SequenceEqual(p.Services)) continue;
            entry.Button.Tag = new ProjectContent(layout, p.Services);
            var dots = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            foreach (var service in p.Services)
            {
                var dot = Mark(palette => palette.Service(service.Provider));
                dot.Width = dot.Height = 6;
                dot.Margin = new(3, 0, 0, 0);
                dots.Children.Add(dot);
            }
            var label = Text(name, 12.5);
            var title = new DockPanel { HorizontalAlignment = HorizontalAlignment.Left, LastChildFill = true };
            DockPanel.SetDock(dots, Dock.Right);
            dots.Margin = new(4, 0, 0, 0);
            title.Children.Add(dots);
            title.Children.Add(label);
            List<FrameworkElement> cells = [title];
            if (meter)
            {
                var mark = Meter(peak > 0 ? Math.Max(0, Score(p)) / peak : 0, palette => palette.Amount);
                mark.Width = 72;
                mark.VerticalAlignment = VerticalAlignment.Center;
                cells.Add(mark);
            }
            List<string> spoken = [name, names];
            var values = p.Services.Where(s => s.Usage.EstimatedPoints != null).ToArray();
            foreach (string k in columns)
            {
                if (k == "quota" && values.Length > 0)
                {
                    var amounts = new TextBlock { FontFamily = PacerFonts.Interface, FontSize = TableFont,
                        TextTrimming = TextTrimming.CharacterEllipsis, TextAlignment = TextAlignment.Right, Width = WidthOf(k),
                        VerticalAlignment = VerticalAlignment.Center };
                    amounts.SetResourceReference(TextBlock.ForegroundProperty, k == Metric ? "SettingsPrimary" : "SettingsSecondary");
                    Typography.SetNumeralAlignment(amounts, FontNumeralAlignment.Tabular);
                    foreach (var service in values)
                    {
                        if (p.Services.Length > 1)
                        {
                            var dot = Mark(palette => palette.Service(service.Provider));
                            dot.Width = dot.Height = 5;
                            dot.Margin = new(amounts.Inlines.Count == 0 ? 0 : 6, 0, 3, 0);
                            amounts.Inlines.Add(new InlineUIContainer(dot)
                                { BaselineAlignment = BaselineAlignment.Center });
                        }
                        amounts.Inlines.Add(Format.Percent(service.Usage.EstimatedPoints));
                    }
                    cells.Add(amounts);
                    spoken.Add(Title(k) + " " + string.Join(", ", values.Select(s => ProviderName(s.Provider) + " " + Format.Percent(s.Usage.EstimatedPoints))));
                    continue;
                }
                string value = k switch
                {
                    "tokens" => Format.TokensCell(p.Usage.Tokens.Total), "value" => Format.Dollars(p.Usage.ApiDollars),
                    "time" => Format.Duration(p.Usage.RunningMS), "hit" => Format.PercentCell(p.Usage.Tokens.HitPercent), _ => "—"
                };
                cells.Add(Cell(value, WidthOf(k), k != Metric));
                spoken.Add(Title(k) + " " + value);
            }
            entry.Button.Content = Row(10, 0, cells.ToArray());
            AutomationProperties.SetName(entry.Button, string.Join(", ", spoken));
        }
        foreach (var key in projectRows.Keys.Except(keep).ToArray()) projectRows.Remove(key);
        if (all.Length > count)
        {
            string title = Labels.Text("showAll", Format.Count(Overview.ProjectCount));
            showAll.Content = title;
            AutomationProperties.SetName(showAll, title);
            rows.Add(showAllDivider);
            rows.Add(showAll);
        }
        ArrangeRows(projectTable, rows);
    }

    private sealed record ProjectContent((string, string, string, bool, bool, int, double, HistoryUsage) Layout,
        HistoryServiceUsage[] Services);
}
