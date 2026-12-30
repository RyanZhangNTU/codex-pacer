using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using static CodexPacer.Windows.HistoryControls;
using static CodexPacer.Windows.HistoryPageParts;

namespace CodexPacer.Windows;

internal sealed partial class HistoryQuotaPage
{
    private AllowanceView? report;

    private void UpdateReport(HistoryMeter? meter)
    {
        if (meter is not HistoryMeter current || recorded == null)
        {
            reports.Child = null;
            report = null;
            return;
        }
        if (report == null || report.Meter != current || report.Place != recorded.GroupPlace(current))
            report = new(this, recorded, current);
        HistoryAllowance? Reading(int minutes) => recorded.Allowances.FirstOrDefault(a => a.Meter == current && a.Minutes == minutes);
        report.Update(Reading(10080), Reading(300));
        reports.Child = report.HasContent ? report.Panel : null;
    }

    private sealed class AllowanceView
    {
        private readonly HistoryQuotaPage page;
        private readonly string provider, prefix;
        private readonly HistoryInk ink;
        private HistoryFormat Format => page.Format;
        private HistoryLabels Labels => page.Labels;
        private readonly Button cycleNote;
        private readonly Border cycleHelp;
        internal HistoryMeter Meter { get; }
        internal int Place { get; }
        private readonly Border recentHead = new(), recentPlot = new(), windowsHead = new(), windowsPlot = new();
        private readonly Border cycles = new(), dots = new(), cycleFacts = new(), weeklyFacts = new();
        private readonly FrameworkElement recent, windows, past, weekly, estimate, warmup;
        private HistoryAllowance? lastSeries, lastShort, lastWeek;
        private string? modelNames;
        internal StackPanel Panel { get; } = new();
        internal bool HasContent => recent.Visibility == Visibility.Visible || windows.Visibility == Visibility.Visible ||
            past.Visibility == Visibility.Visible;

        internal AllowanceView(HistoryQuotaPage page, HistoryNames names, HistoryMeter meter)
        {
            this.page = page;
            Meter = meter;
            Place = names.GroupPlace(meter);
            provider = meter.Provider;
            prefix = Prefix + provider + "." + (meter.Group == null ? "" : meter.Group + ".");
            ink = HistoryPalette.Quota(names, meter);
            FrameworkElement Add(string key, FrameworkElement content, string? note = null,
                FrameworkElement? trailing = null, string? info = null)
            {
                var section = page.kit.Section(Labels.Text(key), content, note, trailing, info, id: prefix + key);
                section.Margin = new(0, 22, 0, 0);
                Panel.Children.Add(Identify(section, prefix + key));
                return section;
            }
            recent = Add("recentHours", Card(recentHead, recentPlot));
            windows = Add("windows", Card(windowsHead, windowsPlot,
                Row(14, 1, LegendItem(Labels.Text("fullWindow"), ink),
                    LegendItem(Labels.Text("openWindow"), p => HistoryPalette.Fade(ink(p), .38)))), Labels.Text("recentDays", "7"));
            cycleHelp = SettingsWindow.InfoBox(Labels.Text("cycleValueNote"));
            cycleNote = SettingsWindow.InfoButton(page.Host.Ui, Labels.Text("pastCycles"), cycleHelp, prefix + "pastCycles");
            cycleFacts.VerticalAlignment = VerticalAlignment.Center;
            past = Add("pastCycles", Stack(0, cycleHelp, Card(Beside(cycles, cycleFacts, 700))), trailing: cycleNote);
            var legend = new WrapPanel();
            legend.Children.Add(LegendItem(Labels.Text("onlyLocal"), ink));
            var other = LegendItem(Labels.Text("alsoOther"), p => HistoryPalette.Fade(p.HighContrast ? p.Highlight : Brushes.Gray, .5));
            other.Margin = new(14, 0, 0, 0);
            legend.Children.Add(other);
            estimate = Beside(Stack(8, Note(Labels.Text("point")), dots, legend), weeklyFacts, 570);
            warmup = Warmup();
            weekly = Add("weekly", Card(new Grid { Children = { estimate, warmup } }), info: Labels.Text("estimator.note"));
        }

        private TextBlock Warmup()
        {
            var line = Note(Labels.Text("warmup"));
            line.TextWrapping = TextWrapping.Wrap;
            return line;
        }

        private static Grid Beside(FrameworkElement plot, FrameworkElement facts, double minimum)
        {
            var grid = Row(22, 0, plot, facts);
            grid.RowDefinitions.Add(new() { Height = GridLength.Auto });
            grid.RowDefinitions.Add(new() { Height = GridLength.Auto });
            facts.Width = 242;
            grid.SizeChanged += (_, e) =>
            {
                bool narrow = e.NewSize.Width < minimum;
                Grid.SetRow(facts, narrow ? 1 : 0);
                Grid.SetColumn(facts, narrow ? 0 : 1);
                facts.Margin = narrow ? new(0, 14, 0, 0) : new(22, 0, 0, 0);
                facts.Width = narrow ? double.NaN : 242;
            };
            return grid;
        }

        internal void Update(HistoryAllowance? week, HistoryAllowance? shortTerm)
        {
            var series = week ?? shortTerm;
            recent.Visibility = series?.Total.Observed != null ? Visibility.Visible : Visibility.Collapsed;
            if (series?.Total.Observed != null &&
                (lastSeries == null || series.Total != lastSeries.Total || !series.Bars.SequenceEqual(lastSeries.Bars)))
                ShowStrip(series);
            lastSeries = series;
            windows.Visibility = shortTerm?.Windows.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
            if (shortTerm is { Windows.Length: > 0 } && (lastShort == null || !shortTerm.Windows.SequenceEqual(lastShort.Windows)))
                ShowWindows(shortTerm);
            past.Visibility = weekly.Visibility = week?.Cycles.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
            if (week is { Cycles.Length: > 0 })
            {
                var last = week.Cycles[^1];
                bool changed = lastWeek == null || !ReferenceEquals(lastWeek, week) && !SameCycles(lastWeek.Cycles, week.Cycles);
                if (changed)
                {
                    cycleNote.Visibility = week.Cycles.Any(c => c.Value != null) ? Visibility.Visible : Visibility.Collapsed;
                    if (cycleNote.Visibility == Visibility.Collapsed)
                    {
                        cycleHelp.Visibility = Visibility.Collapsed;
                        AutomationProperties.SetItemStatus(cycleNote, page.Host.Ui.Text("main.info_hidden"));
                    }
                    ShowChart(cycles, Identify(new HistoryCycles(Format, week, ink), prefix + "cycles"));
                    bool measured = week.Cycles.Any(c => c.Observations.Length > 0);
                    estimate.Visibility = measured ? Visibility.Visible : Visibility.Collapsed;
                    warmup.Visibility = measured ? Visibility.Collapsed : Visibility.Visible;
                    ShowChart(dots, measured ? Identify(new HistoryDots(Format, week, ink), prefix + "dots") : null);
                }
                if (changed || week.AverageUsed != lastWeek?.AverageUsed || week.AverageCycleCount != lastWeek?.AverageCycleCount)
                    cycleFacts.Child = CycleFacts(week);
                string names = string.Join("\n", week.Models.Select(m => page.recorded!.ModelName(provider, m.Model)));
                if (changed || modelNames != names || lastWeek == null || !week.Models.SequenceEqual(lastWeek.Models) ||
                    ShortLimit(shortTerm) != ShortLimit(lastShort))
                    weeklyFacts.Child = LimitFacts(week, last, ShortLimit(shortTerm));
                modelNames = names;
            }
            lastWeek = week;
            lastShort = shortTerm;
        }

        private static double? ShortLimit(HistoryAllowance? shortTerm) =>
            shortTerm?.Cycles.LastOrDefault()?.ApiDollars ?? shortTerm?.TypicalDollars;
        private static bool SameCycles(HistoryCycle[] a, HistoryCycle[] b) => a.Length == b.Length &&
            a.Zip(b).All(pair => (pair.First with { Observations = pair.Second.Observations }) == pair.Second &&
                pair.First.Observations.SequenceEqual(pair.Second.Observations));

        private void ShowStrip(HistoryAllowance series)
        {
            var chart = new HistoryQuotaStrip(Format, series, page.NameOf(provider), ink);
            bool split = series.Total.Local != null || series.Bars.Any(b => b.Local != null);
            void UpdateHead(int? index)
            {
                var bar = index is int i ? series.Bars.ElementAtOrDefault(i) : null;
                var total = bar ?? series.Total;
                string Part(string label, double? value) => Labels.Text(label) + (value != null ? " " + Format.Percent(value) : "");
                List<FrameworkElement> parts = [Value(Format.Percent(total.Observed))];
                if (split || total.Local != null)
                {
                    parts.Add(LegendItem(Part("shortLocal", total.Local), ink));
                    parts.Add(LegendItem(Part("other", total.Other), p => HistoryPalette.Fade(ink(p), .32)));
                }
                var time = Text(bar == null ? "" : Format.Time(bar.Start) + "–" + Format.Time(bar.Start + 900_000), 12, true);
                time.TextAlignment = TextAlignment.Right;
                parts.Add(time);
                recentHead.Child = Row(12, parts.Count - 1, parts.ToArray());
            }
            chart.FocusChanged = UpdateHead;
            UpdateHead(null);
            ShowChart(recentPlot, Identify(chart, prefix + "strip"));
        }

        private void ShowWindows(HistoryAllowance allowance)
        {
            var chart = new HistoryWindows(Format, allowance, ink);
            void UpdateHead(int? index)
            {
                var (title, value, note) = chart.Readout(index);
                windowsHead.Child = Readout(title, value, note);
            }
            chart.FocusChanged = UpdateHead;
            chart.Pick = i =>
            {
                if (!page.IsOpen || page.recorded == null) return;
                var range = HistoryWindows.Range(allowance.Windows[i], page.recorded.Now);
                _ = page.Host.OpenTasks(new(range, Provider: provider));
            };
            UpdateHead(null);
            ShowChart(windowsPlot, Identify(chart, prefix + "windows.chart"));
        }

        private FrameworkElement CycleFacts(HistoryAllowance week)
        {
            List<FrameworkElement> rows = [];
            if (week.AverageUsed is double avg)
            {
                string label = week.AverageCycleCount == 1 ? Labels.Text("oneCycle") : Labels.Text("cycles", Format.Count(week.AverageCycleCount));
                rows.Add(Fact(label, Format.Percent(avg)));
            }
            if (week.Cycles.LastOrDefault(c => c.ExhaustedAt != null)?.ExhaustedAt is long at)
                rows.Add(page.kit.Line("runsOut", Labels.Text("earlyTime", Format.Day(at)), rows.Count > 0, 12));
            if (week.Cycles[^1] is { Provisional: true } current)
            {
                string used = Labels.Text("quotaUsed", Format.Percent(current.Used));
                if (current.Projected != null) used += " · " + Labels.Text("projected", Format.Percent(current.Projected));
                rows.Add(page.kit.Line("cycle", used, rows.Count > 0, 12));
            }
            return Stack(7, rows.ToArray());
        }

        private string Limit(double value) => value >= 10 ? Format.WholeDollars(value) : Format.Dollars(value);

        private FrameworkElement LimitFacts(HistoryAllowance week, HistoryCycle current, double? shortLimit)
        {
            if (current.ApiDollars is not double dollars) return Warmup();
            List<FrameworkElement> rows =
            [
                Row(8, 1, Note(Labels.Text("api")), Note(current.Partial ? Labels.Text("partial") : "")),
                Value(Labels.Text("oneWeek", Limit(dollars)), 20)
            ];
            if (week.Models.Length > 0)
            {
                var basis = Note(Labels.Text("basis"));
                basis.Margin = new(0, 4, 0, 0);
                rows.Add(basis);
                foreach (var cap in week.Models)
                {
                    var name = Text(page.recorded!.ModelName(provider, cap.Model));
                    var extra = Note(cap.Times == 1 ? "" : Labels.Text("timesUsage", Format.Number(cap.Times, 1)));
                    rows.Add(Stack(8, RowDivider(0), Row(6, 0, name, extra, Text(Format.Tokens(cap.Tokens)))));
                }
            }
            if (shortLimit is double cost) rows.Add(page.kit.Line("short", Labels.Text("estimate", Limit(cost))));
            if (current.ChangePercent is double change)
            {
                if (current.PossibleReduction)
                {
                    var warning = Text(Labels.Text("limitDown", Format.Percent(Math.Abs(change))));
                    warning.TextWrapping = TextWrapping.Wrap;
                    warning.SetResourceReference(TextBlock.ForegroundProperty, "SettingsWarning");
                    rows.Add(warning);
                }
                else rows.Add(page.kit.Line("relative", (change > 0 ? "+" : "") + Format.Percent(change)));
            }
            rows.Add(page.kit.Line("confidenceTitle", Labels.Text("confidence", Format.Count(current.Support))));
            return Stack(8, rows.ToArray());
        }
    }
}
