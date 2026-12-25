using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;
using static CodexPacer.Windows.HistoryControls;

namespace CodexPacer.Windows;

internal static class TaskParts
{
    internal static T Identify<T>(T item, string part, string? name = null) where T : FrameworkElement
    {
        AutomationProperties.SetAutomationId(item, "settings.history." + part);
        if (name != null) AutomationProperties.SetName(item, name);
        return item;
    }

    internal static void Show(UIElement view, bool visible) =>
        view.Visibility = visible ? Visibility.Visible : Visibility.Collapsed;

    internal static Button Link(string part, string label, Action click)
    {
        var button = Identify(new Button { Content = label, HorizontalAlignment = HorizontalAlignment.Left }, part, label);
        button.SetResourceReference(FrameworkElement.StyleProperty, "SettingsLink");
        button.Click += (_, _) => click();
        return button;
    }

    internal static HistoryPlace[] Places(IHistoryHost host, HistoryTaskRow task, HistoryPlace[] places, string title)
    {
        if (!host.HideProjects) return places.Where(p => p.Name != title).ToArray();
        return task.Origin == "delegated" || places.Any(p => p.Kind == "collaboration")
            ? [new("collaboration", host.Format.Labels.Text("viaClaude"))] : [];
    }

    // Avoid detaching controls that survive a refresh, including a focused row that moved.
    internal static void ArrangeChildren(Panel panel, IReadOnlyList<FrameworkElement> desired)
    {
        var keep = desired.ToHashSet();
        var children = panel.Children;
        for (int i = children.Count - 1; i >= 0; --i)
            if (!keep.Contains((FrameworkElement)children[i])) children.RemoveAt(i);
        for (int i = 0; i < desired.Count; i++)
        {
            var next = desired[i];
            if (i < children.Count && children[i] == next) continue;
            if (next.IsKeyboardFocusWithin && children.Contains(next))
            {
                while (children[i] != next) children.RemoveAt(i);
                continue;
            }
            if (children.Contains(next)) children.Remove(next);
            children.Insert(i, next);
        }
    }

    internal static TextBlock Heading(string text, int level = 2)
    {
        var block = Text(text, level == 1 ? 22 : 12, level != 1, level == 1 ? FontWeights.Bold : FontWeights.SemiBold);
        AutomationProperties.SetHeadingLevel(block, level == 1 ? AutomationHeadingLevel.Level1 : AutomationHeadingLevel.Level2);
        return block;
    }

    internal static MenuItem Option(string part, string label, bool selected, Action pick)
    {
        var item = Identify(new MenuItem { Header = label.Replace("_", "__", StringComparison.Ordinal),
            IsCheckable = true, IsChecked = selected }, part, label);
        item.Click += (_, _) => pick();
        return item;
    }
}

// Preserve the shell's attached IDs while exposing the settings namespace to UI Automation.
internal sealed class TaskNavigationButton : Button
{
    protected override AutomationPeer OnCreateAutomationPeer() => new Peer(this);
    private sealed class Peer(TaskNavigationButton button) : ButtonAutomationPeer(button)
    {
        protected override string GetAutomationIdCore()
        {
            string id = base.GetAutomationIdCore();
            return id.StartsWith("history.", StringComparison.Ordinal) ? "settings." + id : id;
        }
    }
}

internal sealed class TaskMenuButton : Button
{
    private readonly TextBlock caption;
    private readonly Func<IEnumerable<MenuItem>> choices;
    private readonly string name;

    internal TaskMenuButton(string part, string name, Func<IEnumerable<MenuItem>> choices, string? icon = null)
    {
        this.choices = choices;
        this.name = name;
        TaskParts.Identify(this, part, name);
        caption = Text(name);
        FrameworkElement head = caption;
        if (icon != null)
        {
            var glyph = new System.Windows.Shapes.Path { Width = 13, Height = 13, StrokeThickness = 1.3,
                Data = Geometry.Parse(icon), VerticalAlignment = VerticalAlignment.Center };
            glyph.SetResourceReference(System.Windows.Shapes.Shape.StrokeProperty, "SettingsSecondary");
            head = Row(6, 1, glyph, caption);
        }
        var outline = new Border { BorderThickness = new(1), CornerRadius = new(7), Padding = new(9, 0, 7, 0),
            Child = Row(8, 0, head, Glyph("chevron.down", 12)) };
        outline.SetResourceReference(Border.BorderBrushProperty, "SettingsPickerStroke");
        Content = outline;
        SetResourceReference(StyleProperty, "SettingsSidebarButton");
        Height = 28;
        VerticalAlignment = VerticalAlignment.Center;
        Padding = new(0);
        ContextMenu = TaskParts.Identify(new ContextMenu { PlacementTarget = this, Placement = PlacementMode.Bottom }, part + ".menu", name);
        ContextMenu.Closed += (_, _) => ContextMenu.Items.Clear();
        ContextMenuOpening += (_, _) => Fill();
        Click += (_, _) => OpenMenu();
    }

    internal void SetCaption(string value)
    {
        caption.Text = value;
        AutomationProperties.SetName(this, name == value ? name : name + ", " + value);
    }

    internal void Fill()
    {
        if (ContextMenu.IsOpen) return;
        ContextMenu.Items.Clear();
        foreach (var item in choices()) ContextMenu.Items.Add(item);
    }

    private void OpenMenu()
    {
        Fill();
        if (ContextMenu.Items.Count > 0) ContextMenu.IsOpen = true;
    }

    protected override void OnKeyDown(KeyEventArgs e)
    {
        if (e.Key is Key.Down or Key.F4 || e.SystemKey == Key.Down)
        {
            OpenMenu();
            e.Handled = true;
        }
        else base.OnKeyDown(e);
    }
}

internal sealed class TaskServiceDot : Grid
{
    private readonly HistoryPage owner;
    private readonly FrameworkElement halo;
    private ISystemAppearanceSource? appearance;
    private bool running, animating;

    internal TaskServiceDot(HistoryPage owner, string provider, bool large = false)
    {
        this.owner = owner;
        Width = Height = large ? 15 : 8;
        VerticalAlignment = VerticalAlignment.Center;
        var scale = new ScaleTransform();
        halo = new HistoryDecoration((dc, p, box) =>
            dc.DrawEllipse(HistoryPalette.Fade(p.Service(provider), .45), null, new(box.Width / 2, box.Height / 2), 7.5, 7.5))
            { RenderTransformOrigin = new(.5, .5), RenderTransform = scale, Opacity = 0 };
        Children.Add(halo);
        Children.Add(new HistoryDecoration((dc, p, box) => dc.DrawEllipse(p.Service(provider), null,
            new(box.Width / 2, box.Height / 2), large ? 3.5 : 4, large ? 3.5 : 4)));
        Loaded += (_, _) =>
        {
            appearance = TryFindResource(typeof(ISystemAppearanceSource)) as ISystemAppearanceSource;
            if (appearance != null) appearance.Changed += Motion;
            Motion();
        };
        Unloaded += (_, _) =>
        {
            if (appearance != null) appearance.Changed -= Motion;
            appearance = null;
            Motion();
        };
        IsVisibleChanged += (_, _) => Motion();
    }

    internal void SetRunning(bool value)
    {
        running = value;
        Motion();
    }

    private void Motion()
    {
        bool play = running && owner.Live && IsVisible && IsLoaded && SystemParameters.ClientAreaAnimation &&
            appearance?.Current.Animations != false;
        if (animating == play) return;
        animating = play;
        DoubleAnimation? Pulse(double start, double end) => play
            ? new(start, end, TimeSpan.FromSeconds(1.6)) { RepeatBehavior = RepeatBehavior.Forever,
                EasingFunction = new QuadraticEase { EasingMode = EasingMode.EaseOut } } : null;
        halo.BeginAnimation(OpacityProperty, Pulse(.9, 0));
        var scale = (ScaleTransform)halo.RenderTransform;
        scale.BeginAnimation(ScaleTransform.ScaleXProperty, Pulse(.45, 1));
        scale.BeginAnimation(ScaleTransform.ScaleYProperty, Pulse(.45, 1));
    }
}

// The day, ranked and conversation tables share spacing and column alignment.
internal sealed class TaskTableLine
{
    internal Button Button { get; }
    internal StackPanel View { get; }
    private readonly TaskServiceDot dot;
    private readonly Border divider, badge = new(), values = new(), places = new(), model = new(), selection;
    private readonly TextBlock title, note, result;
    private readonly HistoryTaskTable table;
    private readonly string provider;
    private readonly UiText ui;
    private readonly bool isAgent;
    private bool running;
    private HistoryColumn[] columns = [];
    private HistoryColumn? sorted;
    private int count;
    private string? modelName;
    private HistoryPlace[] shown = [];
    private string[] numbers = [];
    private string? lastTone;

    internal TaskTableLine(HistoryPage owner, HistoryFormat format, string provider, bool agent, Action click)
    {
        this.provider = provider;
        isAgent = agent;
        ui = format.Labels.Catalog;
        table = new(format);
        dot = new(owner, provider);
        title = Text("", 12);
        note = Note("");
        result = Note("");
        var head = Row(7, 0, title, badge, values);
        var tail = Row(12, agent ? 1 : 2, note, result, places, model);
        if (!agent) result.Margin = new(0);
        result.HorizontalAlignment = HorizontalAlignment.Left; // Its width limit would center it.
        note.MaxWidth = agent ? 230 : 180;
        result.MaxWidth = 150;
        tail.MinHeight = 15;
        tail.ClipToBounds = true;
        var content = Row(10, 1, dot, Stack(3, head, tail));
        content.Margin = new(0, agent ? 7 : 8, 0, agent ? 7 : 8);
        Button = new TaskNavigationButton { Content = content };
        Button.SetResourceReference(FrameworkElement.StyleProperty, "SettingsRowButton");
        Button.Click += (_, _) => click();
        selection = new Border { CornerRadius = new(10), Margin = new(4), IsHitTestVisible = false };
        selection.SetResourceReference(Border.BackgroundProperty, "SettingsSelectedFill");
        if (agent) selection.Child = new HistoryDecoration((dc, p, box) =>
        {
            if (p.HighContrast) dc.DrawRoundedRectangle(null, HistoryDrawing.Stroke(p.Highlight, 2), box, 10, 10);
        });
        divider = RowDivider(34);
        View = Stack(0, divider, new Grid { Children = { selection, Button } });
    }

    internal void Update(bool first, string name, string when, string? status, string? tone, HistoryPlace[] visible,
        string? modelLabel, int agents, HistoryColumn[] layout, HistoryColumn? sort, Func<HistoryColumn, string> number,
        bool active, bool main = false, bool selected = false, bool dim = false)
    {
        TaskParts.Show(divider, !first);
        var cellsText = layout.Select(number).ToArray();
        var time = !isAgent && status != null ? when + " · " : when;
        var weight = main ? FontWeights.SemiBold : FontWeights.Normal;
        if (title.Text == name && note.Text == time && result.Text == (status ?? "") && lastTone == tone &&
            title.FontWeight == weight && modelName == modelLabel && count == agents && sorted == sort &&
            selection.Visibility == (selected ? Visibility.Visible : Visibility.Collapsed) && active == running &&
            dot.Opacity == (dim ? .45 : 1) && columns.SequenceEqual(layout) && shown.SequenceEqual(visible) &&
            numbers.SequenceEqual(cellsText)) return;
        numbers = cellsText;
        lastTone = tone;
        TaskParts.Show(selection, selected);
        AutomationProperties.SetItemStatus(Button, selected ? ui.Text("main.panel.selected") : "");
        running = active;
        dot.Opacity = dim ? .45 : 1;
        Motion();
        title.Text = name;
        title.FontWeight = weight;
        note.Text = time;
        if (isAgent) result.Margin = new(when.Length == 0 ? 0 : 12, 0, 0, 0);
        TaskParts.Show(note, when.Length > 0);
        result.Text = status ?? "";
        TaskParts.Show(result, status != null);
        (isAgent ? note : result).SetResourceReference(TextBlock.ForegroundProperty, tone switch
        {
            "failed" => "SettingsErrorText", "interrupted" => "SettingsWarning", _ => "SettingsSecondary"
        });
        if (count != agents)
        {
            count = agents;
            badge.Child = agents > 0 ? table.AgentCount(agents) : null;
        }
        TaskParts.Show(badge, agents > 0);
        if (!shown.SequenceEqual(visible))
        {
            shown = visible;
            places.Child = visible.Length == 0 ? null : HistoryTaskTable.Places(visible, name);
        }
        if (modelName != modelLabel)
        {
            modelName = modelLabel;
            model.Child = modelLabel == null ? null : HistoryTaskTable.Model(modelLabel, null, provider);
            model.MaxWidth = 180;
        }
        if (!columns.SequenceEqual(layout) || sorted != sort)
        {
            columns = layout;
            sorted = sort;
            values.Child = table.Cells(columns, number, sorted, secondary: true);
        }
        var cells = (StackPanel)values.Child;
        for (int i = 0; i < columns.Length; ++i)
        {
            var cell = (TextBlock)cells.Children[i];
            cell.Text = numbers[i];
            AutomationProperties.SetName(cell, table.Name(columns[i]) + " " + cell.Text);
        }
        string? total = badge.Child is Grid g ? AutomationProperties.GetName(g.Children[1]) : null;
        IEnumerable<string?> words = [name, total, when, status, .. visible.Select(p => p.Name), modelLabel,
            .. columns.Select((c, i) => table.Name(c) + " " + numbers[i])];
        AutomationProperties.SetName(Button, string.Join(", ", words.Where(w => !string.IsNullOrEmpty(w))));
        AutomationProperties.SetHelpText(Button, ui.Text("overview.value.help") + " " + ui.Text("overview.quota_used.help"));
    }

    internal void Motion() => dot.SetRunning(running);
}
