using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using static CodexPacer.Windows.HistoryControls;
using Table = CodexPacer.Windows.HistoryTaskTable;

namespace CodexPacer.Windows;

internal sealed partial class HistoryOverviewPage
{
    private void UpdateTable<T>(StackPanel panel, Dictionary<string, TaskRowView> rows, T[] items,
        Func<T, string> key, Action<TaskRowView, T, int> apply)
    {
        var ordered = new List<FrameworkElement>();
        var present = new HashSet<string>();
        foreach (var item in items)
        {
            string id = key(item);
            if (!present.Add(id)) continue;
            if (!rows.TryGetValue(id, out var row)) rows[id] = row = new(this, panel == endings);
            apply(row, item, ordered.Count);
            ordered.Add(row);
        }
        foreach (string id in rows.Keys.Except(present).ToArray()) rows.Remove(id);
        ArrangeItems(panel, ordered);
    }

    private sealed class Cells : StackPanel
    {
        private readonly HistoryOverviewPage page;
        private readonly Dictionary<HistoryColumn, TextBlock> labels = [];
        private readonly bool ending;
        private long? start;

        internal Cells(HistoryOverviewPage page, bool ending, bool header = false, bool minor = false)
        {
            this.page = page;
            this.ending = ending;
            Orientation = Orientation.Horizontal;
            IsHitTestVisible = false;
            HorizontalAlignment = HorizontalAlignment.Right;
            foreach (var col in ending ? Table.Endings(900) : Table.Running(900))
            {
                var label = Text(header ? page.table.Name(col) : "", Table.FontSize, header || minor || ending,
                    header || minor || ending ? FontWeights.Normal : FontWeights.Medium);
                label.Width = Table.Width(col);
                label.TextAlignment = TextAlignment.Right;
                if (labels.Count != 0) label.Margin = new(10, 0, 0, 0);
                labels.Add(col, label);
                Children.Add(label);
            }
            Fit();
        }

        internal void Fit() => labels[HistoryColumn.Tokens].Visibility = page.narrow ? Visibility.Collapsed : Visibility.Visible;

        internal void Set(HistoryUsage? usage, long? since = null, double? rate = null, bool fresh = false,
            string? cost = null, long? runningMS = null, long? endedAt = null)
        {
            start = since;
            foreach (var (col, label) in labels)
            {
                if (col == HistoryColumn.Speed)
                    label.SetResourceReference(TextBlock.ForegroundProperty, fresh ? "SettingsPrimary" : "SettingsSecondary");
                SetCell(col, col switch
                {
                    HistoryColumn.Turn => start is long t ? HistoryFormat.Clock(page.Now - t) : "",
                    HistoryColumn.Speed => rate.HasValue ? page.Format.Rate(rate) : "",
                    HistoryColumn.Quota when usage == null => cost ?? "",
                    HistoryColumn.Time => runningMS is long ms ? page.Format.Duration(ms) : "",
                    HistoryColumn.Ended => endedAt is long at ? page.Format.Ended(at, page.engineTime) : "",
                    _ => page.table.Cell(col, usage)
                });
            }
        }

        private void SetCell(HistoryColumn col, string value)
        {
            var label = labels[col];
            if (label.Text == value) return;
            label.Text = value;
            AutomationProperties.SetName(label, value.Length == 0 ? "" : page.table.Name(col) + " " + value);
        }

        internal void Advance(long now)
        {
            if (!ending && start is long since) SetCell(HistoryColumn.Turn, HistoryFormat.Clock(now - since));
        }
    }

    private sealed class StatusGlyph : Viewbox
    {
        private readonly TaskStatusIcon icon = new();
        private readonly HistoryOverviewPage page;
        private EngineTaskRow? row;
        private string? tone;
        private static DependencyProperty Watch(string name) => DependencyProperty.Register(name, typeof(Brush),
            typeof(StatusGlyph), new PropertyMetadata(null, (d, _) => ((StatusGlyph)d).Draw()));
        private static readonly DependencyProperty CardInk = Watch("CardInk"), AccentInk = Watch("AccentInk");

        internal StatusGlyph(HistoryOverviewPage page, double side)
        {
            this.page = page;
            IsHitTestVisible = false;
            Child = icon;
            Width = Height = side;
            SetResourceReference(CardInk, "SettingsCard");
            SetResourceReference(AccentInk, "SettingsAccent");
            IsVisibleChanged += (_, _) => Motion();
        }

        internal void Update(HistoryIcon value, string id, bool unread = true)
        {
            var next = Table.GlyphRow(value, id, unread);
            if (row == next && value.Tone == tone) return;
            row = next;
            tone = value.Tone;
            Draw();
        }

        private bool Animates => page.Live && IsVisible && SystemParameters.ClientAreaAnimation &&
            (TryFindResource(typeof(ISystemAppearanceSource)) as ISystemAppearanceSource)?.Current.Animations != false;
        internal void Motion() => icon.SetMotion(Animates);

        private void Draw()
        {
            if (row == null) return;
            var palette = new HistoryPalette(this);
            bool light = !palette.Dark;
            Brush ink = palette.HighContrast ? palette.Primary :
                row.Dimmed || tone == "secondary" || row.Symbol == "moon" ? palette.Secondary :
                row.Attention != null || tone == "attention" ? PacerPalette.AttentionShade(light) :
                tone == "danger" || row.Symbol == "xmark.circle" ? PacerPalette.DangerShade(light) :
                tone == "paused" || row.Symbol == "pause.circle" ? PacerPalette.PausedShade(light) :
                palette.Service(row.Provider);
            icon.Ring.SetPreviewTrack(light);
            icon.Show(row, ((SolidColorBrush)ink).Color, Animates, light, palette.HighContrast ? palette.Card.Color : null);
        }
    }

    private sealed class StepView : Border
    {
        private readonly HistoryOverviewPage page;
        private readonly bool primary;
        private HistoryStep? previous;
        private bool warned, ticking;
        private TextBlock? clock;

        internal StepView(HistoryOverviewPage page, bool primary = false)
        {
            this.page = page;
            this.primary = primary;
            IsHitTestVisible = false;
            if (!primary) return;
            string longest = new[] { "overview.runs_command", "activity.tool", "subagent.waiting_parent" }
                .Select(k => page.Ui.Text(k)).MaxBy(s => s.Length)!;
            var room = Row(6, -1, Text(longest), Text("0:00"));
            room.Measure(new(double.PositiveInfinity, double.PositiveInfinity));
            MinWidth = room.DesiredSize.Width;
        }

        internal void Update(HistoryStep step, bool attention = false, bool ticks = true)
        {
            if (previous == step && warned == attention && ticking == ticks) return;
            previous = step;
            warned = attention;
            ticking = ticks;
            var label = Text(step.Text, primary ? 12.5 : 11.5, !primary);
            if (attention) label.SetResourceReference(TextBlock.ForegroundProperty, "SettingsWarning");
            List<FrameworkElement> parts = [label];
            if (step.Command == null && step.Others > 0) parts.Add(Note("+" + page.Format.Count(step.Others)));
            clock = ticks && step.Since != null ? Text("", label.FontSize, true) : null;
            if (clock != null) parts.Add(clock);
            var state = Row(6, 0, parts.ToArray());
            state.HorizontalAlignment = HorizontalAlignment.Left;
            Child = !primary && step.Command != null
                ? Row(10, 1, state, page.Command(step.Command, step.Others, false)) : state;
            Advance(page.Now);
        }

        internal void Advance(long now)
        {
            if (clock != null && previous?.Since is long since) clock.Text = HistoryFormat.Clock(now - since);
        }
    }

    private FrameworkElement Command(string value, int others, bool attention, bool ended = false)
    {
        var command = Text(value, 11.5, !attention);
        command.FontFamily = new FontFamily("Cascadia Mono, Consolas");
        if (ended) return new DecorativeBorder { Child = command };
        if (others == 0) return command;
        var line = Row(6, 0, command, Note("+" + Format.Count(others)));
        line.HorizontalAlignment = HorizontalAlignment.Left;
        return line;
    }

    private sealed class TaskRowView : StackPanel
    {
        private readonly HistoryOverviewPage page;
        private readonly Border divider = RowDivider(), model = new(), places = new(), command = new(), stem = new();
        private readonly StackPanel jobs = new(), branches = new();
        private readonly Dictionary<string, BranchView> groups = [];
        private readonly TextBlock title;
        private readonly StatusGlyph glyph;
        private readonly Button open, chat;
        private readonly Cells cells;
        private readonly StepView state;
        private HistoryPageLink? link;
        private string? conversation;
        private HistoryPlace[]? previousPlaces;
        private string? previousTitle;
        private (string, string?, string, HistorySpeed)? previousModel;
        private (string?, int, bool, bool)? previousCommand;
        private bool waiting;
        private readonly HistoryDecoration highlight;

        internal TaskRowView(HistoryOverviewPage page, bool ending)
        {
            this.page = page;
            state = new(page, true) { Visibility = ending ? Visibility.Collapsed : Visibility.Visible };
            open = page.Plain("", "", () =>
            {
                if (link != null) page.Host.OpenTask(link);
                else if (conversation != null) _ = page.Host.OpenChat(conversation);
            });
            chat = page.Plain("", page.Ui.Text("common.open_chat"), () =>
            {
                if (conversation != null) _ = page.Host.OpenChat(conversation);
            });
            chat.Width = chat.Height = 22;
            chat.Content = Glyph("arrow.up.forward.app", 13);
            chat.HorizontalAlignment = HorizontalAlignment.Right;
            chat.VerticalAlignment = ending ? VerticalAlignment.Center : VerticalAlignment.Top;
            chat.Margin = new(0, ending ? 0 : -2, 0, 0);
            glyph = new(page, ending ? 20 : Table.Icon) { VerticalAlignment = ending ? VerticalAlignment.Center : VerticalAlignment.Top,
                Margin = new(0, ending ? 0 : 2, 0, 0) };
            stem.Width = 1.5;
            stem.Margin = new(0, Table.Icon + 10, 0, 0);
            stem.Opacity = .12;
            stem.SetResourceReference(Border.BackgroundProperty, "SettingsPrimary");
            var icons = new Grid { Width = Table.Icon, IsHitTestVisible = false, Children = { glyph, stem } };
            title = Text("", ending ? 13 : 13.5, weight: FontWeights.SemiBold);
            if (!ending) TwoLines(title);
            cells = new(page, ending);
            var headline = Row(10, 0, title, cells);
            headline.IsHitTestVisible = false;
            var status = ending ? Row(12, 0, places, model) : Row(12, 1, state, places, model);
            status.IsHitTestVisible = command.IsHitTestVisible = jobs.IsHitTestVisible = false;
            status.ClipToBounds = true;
            model.MaxWidth = 210;
            var body = Stack(0, headline, status, command, jobs, branches);
            status.Margin = new(0, ending ? 3 : 5, 0, 0);
            command.Margin = new(0, 5, 0, 0);
            body.Margin = new(0, 0, Table.Button, 0);
            var text = new Grid { Children = { body, chat } };
            var data = Row(Table.Gap, 1, icons, text);
            int pad = ending ? 9 : 14;
            data.Margin = new(Table.Inset, pad, Table.Inset, pad);
            highlight = new HistoryDecoration((dc, palette, rect) =>
            {
                bool hover = open.IsMouseOver || open.IsKeyboardFocused;
                if (waiting || hover)
                    dc.DrawRoundedRectangle(HistoryPalette.Fade(waiting ? palette.Warning : palette.Primary,
                        waiting ? hover ? .13 : .09 : .04), null, rect, 10, 10);
            }) { IsHitTestVisible = false, Margin = new(5) };
            open.MouseEnter += (_, _) => highlight.InvalidateVisual();
            open.MouseLeave += (_, _) => highlight.InvalidateVisual();
            open.IsKeyboardFocusedChanged += (_, _) => highlight.InvalidateVisual();
            Children.Add(divider);
            Children.Add(new Grid { Children = { highlight, open, data } });
        }

        private void Common(string id, int index, string provider, string name, HistoryPlace[] location, string modelName,
            string? effort, HistorySpeed mode, HistoryIcon icon, bool unread, HistoryPageLink? destination, string? chatId, bool ending)
        {
            string part = (ending ? "ended." : "running.") + index;
            divider.Visibility = index == 0 ? Visibility.Collapsed : Visibility.Visible;
            link = destination;
            conversation = chatId;
            title.Text = page.Host.HideProjects ? page.Ui.Text("activity.hidden_name") : name;
            Identify(open, part + ".open", title.Text);
            Identify(chat, part + ".chat", page.Ui.Text("common.open_chat") + " · " + title.Text);
            open.Visibility = link != null || ending && chatId != null ? Visibility.Visible : Visibility.Collapsed;
            chat.Visibility = chatId != null ? Visibility.Visible : Visibility.Collapsed;
            glyph.Update(icon, id, unread);
            if (previousModel != (modelName, effort, provider, mode))
            {
                previousModel = (modelName, effort, provider, mode);
                model.Child = page.table.Model(modelName, effort, provider, mode);
            }
            var shown = page.Host.HideProjects ? Array.Empty<HistoryPlace>() : location;
            if (previousTitle != title.Text || previousPlaces == null || !previousPlaces.SequenceEqual(shown))
            {
                previousTitle = title.Text;
                previousPlaces = shown;
                places.Child = Table.Places(shown, title.Text);
            }
        }

        internal void Update(HistoryEnding value, int index)
        {
            Common(value.Id, index, value.Provider, value.Title, value.Places, value.Model, value.Effort, value.SpeedMode, value.Icon,
                value.Unread, value.Page, value.CanOpen ? value.Activity : null, true);
            title.FontWeight = value.Unread ? FontWeights.SemiBold : FontWeights.Normal;
            model.Opacity = value.Unread ? 1 : .7;
            cells.Set(value.Usage, runningMS: value.RunningMS, endedAt: value.Ended);
            command.Visibility = stem.Visibility = Visibility.Collapsed;
        }

        internal void Update(HistoryOverviewCard item, int index)
        {
            bool known = item.State != "unconfirmed";
            Common(item.Id, index, item.Provider, item.Title, item.Places, item.Model, item.Effort, item.SpeedMode, item.Icon, true,
                item.Page, item.CanOpen && known ? item.Id : null, false);
            if (waiting != (item.State == "waiting"))
            {
                waiting = item.State == "waiting";
                highlight.InvalidateVisual();
            }
            cells.Visibility = known ? Visibility.Visible : Visibility.Collapsed;
            cells.Set(item.Usage, item.TurnStart, item.Rate, item.RateIsFresh, item.Cost);
            var step = page.VisibleStep(item.Step);
            state.Update(step, waiting, known);
            bool last = step.Command == null;
            string? text = page.Host.HideProjects ? null : step.Command ?? item.LastCommand;
            if (previousCommand != (text, step.Others, last, waiting))
            {
                previousCommand = (text, step.Others, last, waiting);
                command.Visibility = text == null ? Visibility.Collapsed : Visibility.Visible;
                command.Opacity = last ? .75 : 1;
                command.Child = text == null ? null : page.Command(text, last ? 0 : step.Others, waiting, last);
            }
            int n = known ? item.Jobs.Length : 0;
            while (jobs.Children.Count > n) jobs.Children.RemoveAt(n);
            for (int i = 0; i < n; i++)
            {
                if (i == jobs.Children.Count) jobs.Children.Add(new StepView(page) { Margin = new(0, 5, 0, 0) });
                ((StepView)jobs.Children[i]).Update(page.VisibleStep(item.Jobs[i]));
            }
            var views = new List<FrameworkElement>();
            foreach (var branch in known ? item.Branches : Array.Empty<HistoryBranch>())
            {
                if (!groups.TryGetValue(branch.Kind, out var group)) groups[branch.Kind] = group = new(page);
                group.Update(branch, item.Provider, "running." + index + "." + branch.Kind);
                views.Add(group);
            }
            foreach (var key in groups.Keys.Where(k => !views.Contains(groups[k])).ToArray()) groups.Remove(key);
            ArrangeItems(branches, views);
            stem.Visibility = groups.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
        }

        internal void Motion()
        {
            glyph.Motion();
            foreach (var group in groups.Values) group.Motion();
        }
        internal void Fit()
        {
            cells.Fit();
            foreach (var group in groups.Values) group.Fit();
        }
        internal void Advance(long now)
        {
            cells.Advance(now);
            state.Advance(now);
            foreach (StepView job in jobs.Children) job.Advance(now);
            foreach (var group in groups.Values) group.Advance(now);
        }
    }

    private HistoryStep VisibleStep(HistoryStep step) => Host.HideProjects ? step with { Command = null } : step;

    private static void TwoLines(TextBlock title)
    {
        title.TextWrapping = TextWrapping.Wrap;
        title.LineHeight = Math.Ceiling(title.FontSize * 1.35);
        title.LineStackingStrategy = LineStackingStrategy.BlockLineHeight;
        title.MaxHeight = 2 * title.LineHeight;
        title.VerticalAlignment = VerticalAlignment.Top;
    }
}
