using System;
using System.Linq;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Documents;
using static CodexPacer.Windows.HistoryControls;
using static CodexPacer.Windows.TaskParts;

namespace CodexPacer.Windows;

internal sealed partial class HistoryTaskDetail
{
    // Flexible gaps keep the numbers in order. The context note gets the space left at the end.
    private sealed class Measures
    {
        internal readonly Grid View = new();
        private readonly TextBlock[] labels = new TextBlock[6], values = new TextBlock[6];
        private readonly TextBlock note = Note("");

        internal Measures(string part)
        {
            for (int i = 0; i < labels.Length; i++)
            {
                if (i != 0) View.ColumnDefinitions.Add(new() { MinWidth = 10 });
                labels[i] = Text("", 12, true);
                values[i] = Value("");
                var column = Stack(2, labels[i], i == 5 ? Row(5, 1, values[i], note) : values[i]);
                column.VerticalAlignment = VerticalAlignment.Top;
                Grid.SetColumn(column, View.ColumnDefinitions.Count);
                View.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
                View.Children.Add(Identify(column, part + "." + i));
            }
            View.SizeChanged += (_, _) => Fit();
        }

        private void Fit()
        {
            if (View.ActualWidth <= 0) return;
            double max = Math.Max(55, (View.ActualWidth - 50) / 6);
            for (int i = 0; i < labels.Length; ++i)
                ((FrameworkElement)View.Children[i]).MaxWidth = i == 5 && note.Text.Length > 0 ? max * 1.55 : max * 1.1;
        }

        internal void Set(int i, string name, string value, string? help = null, bool faint = false, string? detail = null)
        {
            labels[i].Text = name;
            values[i].Text = value;
            values[i].SetResourceReference(TextBlock.ForegroundProperty, faint ? "SettingsSecondary" : "SettingsPrimary");
            AutomationProperties.SetHelpText(values[i], help ?? "");
            AutomationProperties.SetName(values[i], name + " " + value);
            if (i == 5)
            {
                note.Text = detail ?? "";
                Show(note, detail != null);
                Fit();
            }
        }
    }

    private StackPanel summary = null!, splitPanel = null!;
    private TextBlock whole = null!;
    private Measures totals = null!;
    private HistorySplitBar? split;
    private HistoryTimeSplit? priorSplit;
    private string[]? priorDetails;
    private WrapPanel details = null!, splitLegend = null!;

    private void BuildSummary()
    {
        whole = Identify(Heading(Labels.Text("wholeTask")), "task.whole");
        whole.Margin = new(4, 0, 4, 8);
        totals = new("task.summary");
        splitLegend = new() { Margin = new(0, 8, -14, -5) };
        splitPanel = new() { Margin = new(0, 4, 0, 0) };
        splitPanel.Children.Add(splitLegend);
        details = new() { Margin = new(0, 0, -14, -5) };
        summary = Stack(0, whole, Card(totals.View, splitPanel, details));
    }

    private void Usage(Measures strip, HistoryUsage usage)
    {
        strip.Set(1, Labels.Text("tokens"), Format.Tokens(usage.Tokens.Total));
        strip.Set(2, Labels.Text("value"), Format.Dollars(usage.ApiDollars), Host.Ui.Text("overview.value.help"));
        string? paid = usage.Cost != null ? "cost" : usage.Credits != null ? "credits" : null;
        strip.Set(3, paid == null ? table.Name(HistoryColumn.Quota) : Labels.Text(paid),
            paid == "credits" ? Format.Number(usage.Credits!.Value, 2) : Format.Amount(usage),
            paid == null ? Host.Ui.Text("overview.quota_used.help") : null);
    }

    private void UpdateSummary(HistoryTaskPage current)
    {
        var task = current.Task;
        var u = task.Usage;
        Show(whole, current.Live != null);
        totals.Set(0, table.Name(HistoryColumn.Time), table.Cell(HistoryColumn.Time, u));
        Usage(totals, u);
        totals.Set(4, Labels.Text("speed"), Format.Rate(task.Rate.Median), Labels.Text(Many ? "mainMedian" : "rateMedian"));
        totals.Set(5, Labels.Text("hit"), Format.Percent(u.Tokens.HitPercent));
        if (priorSplit != current.Split)
        {
            priorSplit = current.Split;
            Show(splitPanel, current.Split.Total > 0);
            if (split == null)
            {
                split = Identify(new HistorySplitBar(Format, current.Split, task.Provider), "task.split");
                splitPanel.Children.Insert(0, split);
            }
            else split.UpdateSplit(current.Split, task.Provider);
            splitLegend.Children.Clear();
            foreach (var part in split.Parts)
            {
                var item = LegendItem(Labels.Text(part.Key) + " " + Format.Duration(part.Duration), part.Color,
                    part.Key == "subagents" ? HistoryMark.Hatch : HistoryMark.Dot);
                item.Margin = new(0, 0, 14, 5);
                splitLegend.Children.Add(item);
            }
        }

        string[] keys = ["requests", "toolCount", "ttft", "output", "write", "peakContext", "compaction"];
        string[] values =
        [
            Format.Count(Many ? current.Agents.Sum(a => a.Requests) : current.Count), Format.Count(current.ToolCount),
            task.Rate.TtftMS is double ttft ? Format.Seconds(ttft) : "", Format.Tokens(u.Tokens.Output),
            u.Tokens.Write > 0 ? Format.Tokens(u.Tokens.Write) : "",
            current.PeakContextPercent is double peak ? Format.Percent(peak) : "",
            current.Automatic > 0 ? Format.Count(current.Automatic) : ""
        ];
        if (priorDetails != null && priorDetails.SequenceEqual(values)) return;
        priorDetails = values;
        details.Children.Clear();
        for (int i = 0; i < keys.Length; ++i)
        {
            if (values[i].Length == 0) continue;
            var text = Note(Labels.Text(keys[i]) + " ");
            var value = new Run(values[i]);
            value.SetResourceReference(TextElement.ForegroundProperty, "SettingsPrimary");
            text.Inlines.Add(value);
            text.Margin = new(0, 0, 14, 5);
            details.Children.Add(Identify(text, "task.summary." + keys[i], Labels.Text(keys[i]) + " " + values[i]));
        }
    }
}
