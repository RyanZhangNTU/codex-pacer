using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using static CodexPacer.Windows.HistoryControls;

namespace CodexPacer.Windows;

internal sealed partial class HistoryOverviewPage
{
    private sealed class BranchView : StackPanel
    {
        private readonly HistoryOverviewPage page;
        private readonly Dictionary<string, BranchLine> rows = [];
        private readonly StackPanel lines = new();
        private readonly TextBlock heading = Text("", 11.5, true, FontWeights.SemiBold);
        private readonly TextBlock rest = Note("");
        private readonly Grid header;
        private readonly Cells usage;
        private readonly Grid summary;

        internal BranchView(HistoryOverviewPage page)
        {
            this.page = page;
            Margin = new(0, 14, 0, 0);
            AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level3);
            header = Row(8, 1, heading, new Border());
            header.IsHitTestVisible = false;
            Children.Add(header);
            lines.Margin = new(0, 5, 0, 0);
            Children.Add(lines);
            usage = new(page, false, minor: true);
            summary = Row(10, 0, rest, usage);
            summary.Margin = new(28, 5, 0, 0);
            summary.IsHitTestVisible = false;
            Children.Add(summary);
        }

        internal void Update(HistoryBranch branch, string parent, string part)
        {
            heading.Text = branch.Name;
            Identify(heading, part, branch.Name);
            bool empty = branch.Lines.Length == 0;
            rest.Text = branch.Rest ?? "";
            summary.Visibility = branch.Rest != null ? Visibility.Visible : Visibility.Collapsed;
            if (empty && summary.Parent == this)
            {
                Children.Remove(summary);
                Grid.SetColumn(summary, 1);
                summary.Margin = new(8, 0, 0, 0);
                header.Children.Add(summary);
            }
            else if (!empty && summary.Parent == header)
            {
                header.Children.Remove(summary);
                summary.Margin = new(28, 5, 0, 0);
                Children.Add(summary);
            }
            usage.Visibility = branch.RestUsage == null ? Visibility.Collapsed : Visibility.Visible;
            usage.Set(branch.RestUsage);
            lines.Visibility = empty ? Visibility.Collapsed : Visibility.Visible;
            var views = new List<FrameworkElement>();
            var present = new HashSet<string>();
            foreach (var line in branch.Lines)
            {
                if (!present.Add(line.Id)) continue;
                if (!rows.TryGetValue(line.Id, out var row)) rows[line.Id] = row = new(page);
                row.Update(line, branch.Kind == "codex" ? "codex" : parent, part + "." + views.Count, views.Count);
                views.Add(row);
            }
            foreach (var key in rows.Keys.Except(present).ToArray()) rows.Remove(key);
            ArrangeItems(lines, views);
        }

        internal void Fit()
        {
            usage.Fit();
            foreach (var row in rows.Values) row.Numbers.Fit();
        }
        internal void Motion()
        {
            foreach (var row in rows.Values) row.GlyphView.Motion();
        }
        internal void Advance(long now)
        {
            foreach (var row in rows.Values)
            {
                row.Numbers.Advance(now);
                row.Step.Advance(now);
            }
        }
    }

    private sealed class BranchLine : Grid
    {
        private readonly HistoryOverviewPage page;
        private readonly Button open;
        private readonly Border model = new() { MaxWidth = 190 };
        private readonly TextBlock title = Text("", 12.5);
        private readonly Grid details;
        private readonly HistoryDecoration dot;
        private HistoryPageLink? link;
        private (string?, string?, string, HistorySpeed)? previous;
        private string provider = "";
        internal Cells Numbers { get; }
        internal StepView Step { get; }
        internal StatusGlyph GlyphView { get; }

        internal BranchLine(HistoryOverviewPage page)
        {
            this.page = page;
            open = page.Plain("", "", () => { if (link != null) page.Host.OpenTask(link); });
            open.Margin = new(-6, 0, -6, 0);
            Children.Add(RowHighlight(open));
            GlyphView = new(page, 20);
            dot = new HistoryDecoration((dc, palette, area) => dc.DrawEllipse(palette.Service(provider), null,
                new Point(area.Width / 2, area.Height / 2), 3, 3)) { Width = 20, Height = 20 };
            var icon = new Grid { Children = { GlyphView, dot } };
            TwoLines(title);
            Numbers = new(page, false, minor: true);
            Step = new(page);
            details = Row(12, 0, Step, model);
            var body = Row(8, 1, icon, Stack(2, Row(10, 0, title, Numbers), details));
            body.IsHitTestVisible = false;
            body.Margin = new(0, 5, 0, 5);
            Children.Add(body);
        }

        internal void Update(HistoryBranchLine line, string service, string part, int index)
        {
            if (provider != service)
            {
                provider = service;
                dot.InvalidateVisual();
            }
            link = line.Page;
            title.Text = !page.Host.HideProjects ? line.Title : line.Icon != null ? page.Ui.Text("activity.hidden_name")
                : page.Labels.Text("agentFallback", page.Format.Count(index + 1));
            Identify(open, part + ".open", title.Text);
            open.Visibility = link != null ? Visibility.Visible : Visibility.Collapsed;
            Numbers.Set(line.Usage, line.Since, line.Rate);
            GlyphView.Visibility = line.Icon == null ? Visibility.Collapsed : Visibility.Visible;
            dot.Visibility = line.Icon == null ? Visibility.Visible : Visibility.Collapsed;
            if (line.Icon != null) GlyphView.Update(line.Icon, line.Id);
            details.Visibility = line.Step != null || line.Model != null ? Visibility.Visible : Visibility.Collapsed;
            Step.Visibility = line.Step == null ? Visibility.Collapsed : Visibility.Visible;
            if (line.Step != null) Step.Update(page.VisibleStep(line.Step), line.NeedsUser);
            if (previous != (line.Model, line.Effort, provider, line.SpeedMode))
            {
                previous = (line.Model, line.Effort, provider, line.SpeedMode);
                model.Child = line.Model == null ? null : page.table.Model(line.Model, line.Effort, provider, line.SpeedMode);
            }
        }
    }
}
