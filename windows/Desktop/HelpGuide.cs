using System;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Shapes;

namespace CodexPacer.Windows;

internal sealed partial class GuideContent
{
    private GuidePageTransition? helpTransition;
    private bool helpAnimations, helpDark;

    internal void SetHelpMotion(bool enabled, bool dark)
    {
        if (helpTransition == null) return;
        helpAnimations = enabled; helpDark = dark;
        bool play = enabled && IsLoaded && IsVisible;
        if (!play) helpTransition.Finish();
        SetGuideMotion(play, dark);
    }

    internal void Help(bool animations, bool dark)
    {
        Reset();
        var quick = new Grid { Margin = new Thickness(0, 0, 0, 12) };
        Button[] tiles = [
            QuickTile(Button(ui.Text("help.quick.welcome"), "help.quick.welcome", welcome), "hand.wave", "help.quick.welcome_detail", false),
            QuickTile(Link("help.link.guide", "manual"), "book", "help.quick.guide_detail", true),
            QuickTile(Link("help.link.issues", "issues"), "exclamationmark.bubble", "help.quick.issues_detail", true)
        ];
        foreach (var tile in tiles)
        {
            if (quick.Children.Count > 0) quick.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(10) });
            Grid.SetColumn(tile, quick.ColumnDefinitions.Count);
            quick.ColumnDefinitions.Add(new ColumnDefinition()); quick.Children.Add(tile);
        }
        Children.Add(quick);

        var body = new StackPanel();
        var tabs = new WrapPanel { Margin = new Thickness(0, 0, 0, 14) };
        AutomationProperties.SetName(tabs, ui.Text("settings.pane.help")); body.Children.Add(tabs);
        var host = new Grid();
        var pane = new StackPanel { VerticalAlignment = VerticalAlignment.Top };
        host.Children.Add(pane); body.Children.Add(host);
        var card = Card(body, new Thickness(15, 11, 15, 15));
        card.CornerRadius = new CornerRadius(14); card.Margin = new Thickness(0);
        AutomationProperties.SetAutomationId(card, "help.card"); Children.Add(card);
        pane.SizeChanged += (_, e) => host.MinHeight = Math.Max(host.MinHeight, e.NewSize.Height);
        helpTransition = new(host, pane);
        void Motion() => SetHelpMotion(helpAnimations, helpDark);
        Loaded += (_, _) => Motion(); Unloaded += (_, _) => Motion(); IsVisibleChanged += (_, _) => Motion();
        SetHelpMotion(animations, dark);

        // A mode change can replace the current demo while Refresh is walking its callbacks.
        Action? refreshPane = null;
        refresh.Add(() => refreshPane?.Invoke());
        foreach (string tab in new[] { "bar", "task", "everyday", "collaboration" })
        {
            string key = "help.tab." + tab, name = ui.Text(key);
            var label = new StackPanel { Orientation = Orientation.Horizontal };
            label.Children.Add(HelpTabMark(tab));
            label.Children.Add(new TextBlock { Text = name, Margin = new Thickness(7, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center });
            var choice = new RadioButton { Style = (Style)FindResource("SettingsHelpTab"), Content = label, Margin = new Thickness(0, 0, 4, 0) };
            Identify(choice, key, name);
            choice.Checked += (_, _) => ShowPane();
            void ShowPane()
            {
                bool taskbar = Preferences.TaskbarMode;
                Action? refreshOpenMode = null;
                helpTransition.Begin(guideMotion && pane.Children.Count > 0);
                SetGuideMotion(false, helpDark); EndGuidePage();
                foreach (UIElement child in pane.Children) PageAccessibility.Retire(child);
                pane.Children.Clear();
                if (tab == "collaboration")
                {
                    var intro = new CollaborationIntro(ui, help: true);
                    intro.OpenSettings += () => settings("collaboration");
                    drawGuide = _ => intro.SetMotion(guideMotion);
                    intro.SetMotion(false); pane.Children.Add(intro);
                }
                else if (catalog.Samples is { Help: { } help } samples)
                {
                    switch (tab)
                    {
                        case "bar": BarGuide(pane, samples.Badge, help, taskbar); break;
                        case "task": TaskRowGuide(samples, pane, help: true); break;
                        case "everyday": refreshOpenMode = EverydayGuide(pane, samples, help, taskbar); break;
                    }
                }
                else pane.Children.Add(Text(ui.Text("windows.settings.apply_failed")));
                refreshPane = () =>
                {
                    if ((tab is "bar" or "everyday") && taskbar != Preferences.TaskbarMode) ShowPane();
                    else refreshOpenMode?.Invoke();
                };
                Motion();
            }
            tabs.Children.Add(choice);
        }
        ((RadioButton)tabs.Children[0]).IsChecked = true;
    }

    private Button QuickTile(Button button, string symbol, string detailKey, bool external)
    {
        var row = new DockPanel { MinHeight = 36 };
        var icon = FeatureSymbol(symbol, 26); icon.Margin = new Thickness(0, 0, 9, 0); row.Children.Add(icon);
        if (external)
        {
            var arrow = new IconGlyph { Symbol = "arrow.up.right", Width = 9, Height = 9, VerticalAlignment = VerticalAlignment.Top };
            arrow.SetResourceReference(IconGlyph.InkProperty, "SettingsSecondary"); DockPanel.SetDock(arrow, Dock.Right); row.Children.Add(arrow);
        }
        var words = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        string title = AutomationProperties.GetName(button), detail = ui.Text(detailKey);
        words.Children.Add(Text(title, 13, true)); words.Children.Add(Text(detail, 11)); row.Children.Add(words);
        AutomationProperties.SetHelpText(button, detail);
        button.Style = (Style)FindResource("SettingsQuickTile"); button.ContentTemplate = null; button.Content = row;
        button.Margin = new Thickness(0); button.VerticalAlignment = VerticalAlignment.Stretch; button.MinHeight = 52;
        return button;
    }

    private static FrameworkElement HelpTabMark(string tab)
    {
        if (tab == "collaboration")
        {
            var pair = new Canvas { Width = 21, Height = 16 };
            GuideArt.Place(pair, ProviderIcon.Tile("claude", 13), 0, 0);
            GuideArt.Place(pair, ProviderIcon.Tile("codex", 12), 8, 4);
            return new DecorativeBorder { Child = pair };
        }
        var mark = new Path { Width = 16, Height = 16, StrokeThickness = 1.5, StrokeStartLineCap = PenLineCap.Round,
            StrokeEndLineCap = PenLineCap.Round, StrokeLineJoin = PenLineJoin.Round, VerticalAlignment = VerticalAlignment.Center,
            Data = Geometry.Parse(tab switch
            {
                "bar" => "M1.5,3.5 H14.5 V8 Q14.5,10 12,10 H4 Q1.5,10 1.5,8 Z M4.5,6.6 h0.6 M9,6.6 h3",
                "task" => "M7.5,8 A3,3 0 1 1 1.5,8 A3,3 0 1 1 7.5,8 M9.5,6 h5 M9.5,10 h3.4",
                _ => "M3,1.5 L13.5,8.5 L8.5,9 L11,14 L8.5,15 L6,10 L3,13 Z"
            }) };
        mark.SetResourceReference(Shape.StrokeProperty, "SettingsAccent"); return mark;
    }
}
