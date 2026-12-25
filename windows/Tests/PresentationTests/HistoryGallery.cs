using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Automation.Provider;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using CodexPacer.Windows;
using static CodexPacer.Windows.HistoryControls;

internal static class HistoryGallery
{
    private static readonly SystemAppearance Contrast = new(true, false, true, false, 22621, true,
        new(Colors.Black, Colors.White, Colors.Black, Colors.White, Colors.Yellow, Colors.Black, Colors.Gray));

    private static IEnumerable<(string Id, HistoryChart Chart)> Charts(HistorySamples data)
    {
        var f = data.Format;
        var labels = f.Labels;
        HistoryInk blue = p => p.Read;
        HistoryInk codex = p => p.Service("codex");
        foreach (var stats in new[] { data.Week, data.Month, data.Year })
        {
            var overview = stats.Overview;
            var axis = new HistoryStatsAxis(overview, f);
            var metric = overview.Metric("tokens")!;
            var bars = metric.Groups["service"].SelectMany(s => s.Values.Select((v, i) =>
                new HistoryBar(i, stats.ProviderName(s.Group.Provider!), p => p.Service(s.Group.Provider!), v,
                    overview.Period == "year" ? s.Group.Provider! : ""))).ToArray();
            yield return ("columns-" + overview.Period, new HistoryColumns(f, labels.Text("tokens"), axis.Labels, bars,
                HistoryScale.Ticks(HistoryColumns.Maximum(bars)), v => f.Tokens(v), 184)
                { Average = metric.Values.Average(), Current = axis.Current, Labeled = axis.Labeled });
        }
        var month = data.Month.Overview;
        var names = new HistoryStatsAxis(month, f);
        var model = month.Models[0];
        yield return ("range", new HistoryRangeChart(f, labels.Text("speed"), names.Labels, model.ByDate,
            codex, v => f.Rate(v), band => f.Rate(band.Median), model.Previous?.Median) { Labeled = names.Labeled, Current = names.Current });
        yield return ("range-bar", new HistoryRangeBar(f, labels.Text("speed"), model.Speed, 160, codex) { Width = 96 });
        yield return ("hours", new HistoryHeatMap(f, HistoryHeatMap.Rows(month, f), month.Metric("tokens")!.Heat, blue, v => f.Tokens(v)));
        yield return ("activity", new HistoryActivityGrid(f, month.Activity));
        var weekly = data.Quota.Allowances[0];
        yield return ("strip", new HistoryQuotaStrip(f, weekly, data.Quota.ProviderName(weekly.Provider)));
        yield return ("windows", new HistoryWindows(f, data.Quota.Allowances[1]));
        yield return ("cycles", new HistoryCycles(f, weekly) { Width = 416 });
        yield return ("dots", new HistoryDots(f, weekly) { Width = 416 });
        var page = data.Finished.Page!;
        yield return ("timeline", new HistoryTimeline(f, page, selection: 4));
        yield return ("zoom", new HistoryTimeline(f, page, page.Messages[0] with { End = page.Task.Start + 120_000 }));
        yield return ("live", new HistoryLiveChart(f, data.Running.Page!, data.Now));
        yield return ("split", new HistorySplitBar(f, page.Split, page.Task.Provider));
    }

    private static FrameworkElement Controls(HistorySamples data)
    {
        var f = data.Format;
        var labels = f.Labels;
        var kit = new HistoryControls(f);
        var table = new HistoryTaskTable(f);
        HistoryInk service = p => p.Service("codex");
        var task = data.Finished.Page!.Task;
        var columns = HistoryTaskTable.All(695);
        var options = new[] { ("tokens", labels.Text("tokens")), ("value", labels.Text("value")), ("time", labels.Text("time")) };
        var segment = Segmented(labels.Text("usage"), options, "tokens", _ => { });
        var controls = Row(8, 4, kit.Arrow(false, () => { }), kit.Arrow(true, () => { }), segment,
            Menu(labels.Text("usage"), options, "time", _ => { }), new Border(), kit.FilterTag("sample-app", () => { }));
        var filters = Row(6, 3, kit.Chip(labels.Text("all"), null, true, () => { }), kit.Chip("Codex", "codex", false, () => { }),
            kit.Chip("Claude Code", "claude", false, () => { }), new Border(), kit.ShadeScale(HistoryActivityGrid.Shades));
        var cells = table.Cells(columns, c => c == HistoryColumn.Speed ? f.Rate(task.Rate.Median) : table.Cell(c, task.Usage));
        var row = Stack(4, Row(10, 0, Text(data.Finished.Title!), table.AgentCount(task.Agents), cells),
            Row(10, 1, Note(f.Times(task)), HistoryTaskTable.Places(data.Finished.Places, data.Finished.Title!), HistoryTaskTable.Model("Astra", "High", "codex")));
        row.Margin = new(16, 9, 16, 9);
        var second = Row(10, 0, Text(data.Running.Title!), table.Cells(columns, c => table.Cell(c, task.Usage), secondary: true));
        second.Margin = new(16, 9, 16, 9);
        var card = Surface(Stack(0, RowHighlight(row, service), RowDivider(16), second));
        var meter = Meter(.65, service);
        var hatch = Hatch(service); hatch.Height = 10;
        var legend = Legend([new("Codex", service, f.Tokens(1200000)), new("Claude Code", p => p.Service("claude"), f.Tokens(800000)),
            new(labels.Text("otherGroup"), p => p.Other, null)]);
        return Stack(22, controls, filters, kit.Section(labels.Text("usage"), Card(
            Numbers(new(labels.Text("time"), f.Duration(task.Usage.RunningMS)), new(labels.Text("tokens"), f.Tokens(task.Usage.Tokens.Total)),
                new(labels.Text("value"), f.Dollars(task.Usage.ApiDollars)), new(labels.Text("speed"), f.Rate(task.Rate.Median), Faint: true)),
            legend, Row(15, 1, Fact(labels.Text("hit"), f.Percent(task.Usage.Tokens.HitPercent)), meter),
            kit.Line("value", f.Dollars(task.Usage.ApiDollars)), hatch,
            Row(14, 3, LegendItem(labels.Text("model"), service), LegendItem(labels.Text("subagents"), service, HistoryMark.Hatch),
                LegendItem(labels.Text("median"), service, HistoryMark.Bar), LegendItem(labels.Text("waitShort"), p => p.Secondary, HistoryMark.Outline))),
            note: data.Week.Overview.Title, trailing: Readout(labels.Text("avg"), f.Tokens(280000), dashed: true),
            info: labels.Text("activityNote"), open: () => { }),
            kit.Section(labels.Text("timeline"), card, trailing: table.ColumnNames(columns, end: 0)),
            Card(kit.Nothing(() => { })));
    }

    private static Border Host(FrameworkElement content, UiText ui, bool dark, bool contrast, double scale)
    {
        var root = new Border { Width = 740, Padding = new(20), Language = PacerFonts.RenderingLanguage(ui),
            UseLayoutRounding = true, SnapsToDevicePixels = true };
        VisualTreeHelper.SetRootDpi(root, new DpiScale(scale, scale));
        root.Resources.MergedDictionaries.Add(new ResourceDictionary { Source = new Uri("/CodexPacer;component/SettingsStyles.xaml", UriKind.Relative) });
        SettingsPalette.Apply(root.Resources, dark, true, contrast ? Contrast : null, main: true);
        root.SetResourceReference(Border.BackgroundProperty, "SettingsBackground");
        root.Child = content;
        return root;
    }
    private static RenderTargetBitmap Render(Border root, double scale)
    {
        root.Measure(new Size(root.Width, double.PositiveInfinity));
        root.Arrange(new Rect(root.DesiredSize));
        root.UpdateLayout();
        var target = new RenderTargetBitmap((int)Math.Ceiling(root.ActualWidth * scale), (int)Math.Ceiling(root.ActualHeight * scale),
            96 * scale, 96 * scale, PixelFormats.Pbgra32);
        target.Render(root);
        return target;
    }

    private static void Write(string path, RenderTargetBitmap target)
    {
        var encoder = new PngBitmapEncoder();
        encoder.Frames.Add(BitmapFrame.Create(target));
        using var stream = File.Create(path);
        encoder.Save(stream);
    }

    internal static void Save(string folder)
    {
        foreach (string language in new[] { "en", "zh-Hans" })
        foreach (bool dark in new[] { false, true })
        {
            var data = new HistorySamples(language);
            string path = Path.Combine(folder, language + (dark ? "-dark" : "-light"));
            Directory.CreateDirectory(path);
            void SaveView(string id, FrameworkElement view) => Write(Path.Combine(path, id + ".png"),
                Render(Host(view, data.Format.Labels.Catalog, dark, false, 1.5), 1.5));
            foreach (var (id, chart) in Charts(data))
            {
                var title = AutomationProperties.GetName(chart);
                var card = new HistoryControls(data.Format).Section(title, Card(chart));
                SaveView(id, card);
            }
            SaveView("controls", Controls(data));
            void SaveTaskPage(string id, FrameworkElement view)
            {
                var root = Host(view, data.Format.Labels.Catalog, dark, false, 1.5);
                root.Padding = new(0, 20, 0, 20);
                foreach (int width in new[] { 640, 900 })
                {
                    root.Width = width;
                    Write(Path.Combine(path, $"{id}-{width}.png"), Render(root, 1.5));
                }
            }
            HistoryTasksChecks.Gallery(data, SaveTaskPage);
            HistoryTaskDetailChecks.Gallery(data, SaveTaskPage);
            foreach (int width in new[] { 640, 900 })
            foreach (var (id, view) in HistoryOverviewChecks.Gallery(data).Concat(HistoryRecordsChecks.Gallery(data)))
            {
                var root = Host(view, data.Format.Labels.Catalog, dark, false, 1.5);
                root.Width = width + root.Padding.Left + root.Padding.Right;
                Write(Path.Combine(path, id + "-" + width + ".png"), Render(root, 1.5));
            }
        }
    }

    internal static void CheckRendering(HistorySamples data)
    {
        foreach (var (dark, contrast) in new[] { (false, false), (true, false), (true, true) })
        foreach (double scale in new[] { 1d, 1.5 })
        {
            foreach (var (id, chart) in Charts(data))
            {
                void Assert(bool ok, string test)
                {
                    if (!ok) throw new InvalidOperationException($"History {id} {test}, dark={dark}, contrast={contrast}, scale={scale}");
                }
                var root = Host(chart, data.Format.Labels.Catalog, dark, contrast, scale);
                root.SetResourceReference(Border.BackgroundProperty, "SettingsCard");
                var image = Render(root, scale);
                int stride = image.PixelWidth * 4;
                byte[] pixels = new byte[stride * image.PixelHeight];
                image.CopyPixels(pixels, stride, 0);
                int changes = 0;
                for (int i = 4; i < pixels.Length; i += 4)
                    if (pixels[i] != pixels[0] || pixels[i + 1] != pixels[1] || pixels[i + 2] != pixels[2]) changes++;
                Assert(changes > 10 && VisualTreeHelper.GetChildrenCount(chart) == 0, "paint and visual count");
                if (chart is HistoryColumns or HistoryCycleChart or HistoryWindows or HistoryRangeChart or HistoryTracks)
                {
                    Assert(chart.Plot.Left > 6 && chart.Plot.Right <= chart.ActualWidth, "left axis");
                    var drawing = VisualTreeHelper.GetDrawing(chart);
                    Assert(drawing != null && Drawings(drawing).OfType<GlyphRunDrawing>().Any(g => g.Bounds.Right <= chart.Plot.Left &&
                        g.Bounds.Top < chart.Plot.Bottom - 2), "left labels");
                }
                int? focus = null;
                int picks = 0;
                chart.FocusChanged = i => focus = i;
                chart.Pick = _ => picks++;
                var peer = UIElementAutomationPeer.CreatePeerForElement(chart)!;
                Assert(chart.Focusable && !string.IsNullOrWhiteSpace(peer.GetName()), "automation name");
                var value = (IValueProvider)peer.GetPattern(PatternInterface.Value)!;
                var plot = chart.Plot;
                chart.HoverAt(new(plot.Left + .10 * plot.Width, plot.Top + .25 * plot.Height));
                Assert(focus != null && value.Value.Length > 0, "hover and spoken value");
                chart.HoverAt(new(-1, -1));
                Assert(focus == null, "pointer left");
                chart.HandleKey(Key.Home);
                int? home = chart.FocusedIndex;
                Assert(home != null && chart.HandleKey(Key.Right) && value.Value.Length > 0, "arrow keys");
                if (chart is not HistoryRangeBar) Assert(chart.FocusedIndex != home, "column movement");
                chart.HandleKey(Key.Left);
                if (chart is HistoryHeatMap) for (int i = 0; i < 10; i++) chart.HandleKey(Key.Right);
                if (chart is HistoryActivityGrid) chart.HandleKey(Key.End);
                chart.HandleKey(Key.Enter); chart.HandleKey(Key.Space);
                Assert(picks == (chart is HistoryQuotaStrip ? 0 : 2), "activation and empty columns");
                if (chart is HistoryTracks tracks)
                {
                    string? agent = null;
                    tracks.PickAgent = agentId => agent = agentId;
                    tracks.HandleKey(Key.End);
                    tracks.HandleKey(Key.Space);
                    Assert(agent != null, "agent selection");
                    if (chart is HistoryLiveChart live)
                    {
                        live.Advance(data.Now + 1000);
                        Assert(live.End == data.Now + 1000 && live.End - live.Start == 900_000, "live clock");
                    }
                }
                Render(root, scale);
            }
            var controls = Host(Controls(data), data.Format.Labels.Catalog, dark, contrast, scale);
            Render(controls, scale);
            var button = Descendants(controls).OfType<Button>().Single(b => AutomationProperties.GetAutomationId(b).EndsWith(".info", StringComparison.Ordinal));
            button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            if (AutomationProperties.GetItemStatus(button) != data.Format.Labels.Catalog.Text("main.info_shown") || button.ToolTip != null)
                throw new InvalidOperationException("History disclosure");
            Render(controls, scale);
        }
        CheckDenseTask(data);
    }

    private static void CheckDenseTask(HistorySamples data)
    {
        var page = data.Finished.Page!;
        long start = page.Task.Start;
        var lanes = Enumerable.Range(0, 4096).Select(i => new HistoryLane("tool", "tool" + i, start + i, start + i + 20)).ToArray();
        var samples = Enumerable.Range(0, 6000).Select(i => page.Timeline[0] with
        {
            Start = start + i * 100, End = start + i * 100 + 99, Number = i + 1
        }).ToArray();
        var chart = new HistoryTimeline(data.Format, page with { Lanes = lanes, Timeline = samples, Agents = [] });
        var root = Host(chart, data.Format.Labels.Catalog, false, false, 2);
        Render(root, 2);
        var drawing = VisualTreeHelper.GetDrawing(chart);
        if (drawing == null || Drawings(drawing).Count() >= 10_000 || VisualTreeHelper.GetChildrenCount(chart) != 0)
            throw new InvalidOperationException("Dense timeline must merge coincident marks");
        int? offset = null;
        chart.PickRequest = value => offset = value;
        chart.HandleKey(Key.End);
        chart.HandleKey(Key.Enter);
        if (offset != 5999) throw new InvalidOperationException("Dense timeline lost its last request");
        SettingsPalette.Apply(root.Resources, true, true, main: true);
        Render(root, 2);
        var dark = new HistoryPalette(root);
        if (!Drawings(VisualTreeHelper.GetDrawing(chart)!).OfType<GeometryDrawing>().Any(d =>
            d.Brush is SolidColorBrush b && b.Color == dark.Output.Color))
            throw new InvalidOperationException("Chart did not follow the window theme");
    }
    private static IEnumerable<Drawing> Drawings(Drawing drawing)
    {
        if (drawing is DrawingGroup group) return group.Children.SelectMany(Drawings);
        return [drawing];
    }
    private static IEnumerable<DependencyObject> Descendants(DependencyObject parent)
    {
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(parent); i++)
        {
            var child = VisualTreeHelper.GetChild(parent, i);
            yield return child;
            foreach (var item in Descendants(child)) yield return item;
        }
    }
}
