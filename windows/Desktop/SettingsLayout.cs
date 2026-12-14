using System.Collections.Generic;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;

namespace CodexPacer.Windows;

internal sealed partial class SettingsWindow
{
    private Border? layoutTabs;
    private readonly Dictionary<string, RadioButton> layoutChoices = new();

    private void SetSubtitle(string key)
    {
        paneSubtitle.Text = ui.Text(key); paneSubtitle.Visibility = Visibility.Visible;
    }

    private void BuildLayout()
    {
        form.MaxWidth = CollapsedEditorOpen ? ColumnWidth : PanelPageWidth;
        if (layoutTabs == null)
        {
            var tabs = new UniformGrid { Columns = 2 };
            foreach (string tab in new[] { "collapsedBar", "expandedPanel" })
            {
                string title = PaneTitle(tab);
                var choice = new RadioButton { Style = (Style)FindResource("SettingsLayoutTab"), GroupName = "settings.layout.tabs",
                    Content = title, Tag = PaneSymbol(tab) };
                Identify(choice, "settings.layout.tab." + tab, title);
                choice.Checked += async (_, _) => { if (!synchronizing && activePane == "layout") await NavigateAsync("layout", tab); };
                tabs.Children.Add(choice); layoutChoices.Add(tab, choice);
            }
            layoutTabs = new Border { Width = 380, Padding = new Thickness(3), CornerRadius = new CornerRadius(11), Child = tabs,
                HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 18, 0, 0) };
            layoutTabs.SetResourceReference(Border.BackgroundProperty, "SettingsFill");
            Identify(layoutTabs, "settings.layout.tabs", PaneTitle("layout"));
            defaultHeader.Children.Add(layoutTabs);
        }
        foreach (var choice in layoutChoices.Values) editors.Add(choice);
        RefreshLayoutTabs();
        if (CollapsedEditorOpen) BuildCollapsed(); else BuildExpandedPanel();
    }

    private void RefreshLayoutTabs()
    {
        if (activePane != "layout") return;
        bool taskbar = session.Current.TaskbarMode;
        SetSubtitle(taskbar ? "windows.taskbar_layout_subtitle" : "layout.subtitle");
        foreach (var (tab, choice) in layoutChoices)
        {
            if (tab == "collapsedBar") choice.Content = taskbar ? ui.Text("windows.taskbar") : PaneTitle(tab);
            choice.IsChecked = tab == layoutTab;
        }
    }

    private void AddEditorHint(string key, Button restore)
    {
        var line = new DockPanel { MinHeight = 24, Margin = new Thickness(0, 0, 0, 8) };
        restore.Margin = new Thickness(12, 0, 0, 0); DockPanel.SetDock(restore, Dock.Right); line.Children.Add(restore);
        var hint = Detail(ui.Text(key)); hint.FontSize = 12.5; hint.VerticalAlignment = VerticalAlignment.Center; line.Children.Add(hint);
        form.Children.Add(line);
    }
}
