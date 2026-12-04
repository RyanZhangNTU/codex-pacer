using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;

namespace CodexPacer.Windows;

internal sealed partial class SettingsWindow
{
    private RadioButton? notchChoice, freeChoice;
    private FrameworkElement? positionRow;
    private Button? positionReset;
    private ComboBox? displayChoice;
    private CheckBox? fullscreenChoice, perDisplayChoice;
    private TextBlock? positionDisplayName;
    private TextBlock? displayStatus;
    private IReadOnlyList<DisplayMonitor>? displayItemsSource;
    private sealed record DisplayOption(string Mode, DisplayMonitor? Monitor);

    private void ClearPosition()
    {
        notchChoice = freeChoice = null; positionReset = null; positionRow = null;
        displayChoice = null; fullscreenChoice = perDisplayChoice = null;
        positionDisplayName = displayStatus = null; displayItemsSource = null;
    }
    private void BuildPosition()
    {
        SetSubtitle("position.subtitle");
        positionDisplayName = Label("", 11.5); positionDisplayName.Margin = new Thickness(4, 0, 15, 8); positionDisplayName.TextTrimming = TextTrimming.CharacterEllipsis;
        positionDisplayName.MaxWidth = 260; positionDisplayName.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary");
        Identify(positionDisplayName, "settings.position.current", "");
        positionDisplayName.HorizontalAlignment = HorizontalAlignment.Right;
        form.Children.Add(positionDisplayName);
        // Both positions are shown moving, with the welcome guide's scenes, as on the Mac.
        notchChoice = ArtChoice("settings.position.island", ui.Text("settings.notch"), "settings.position.modes", ModeScene(new WelcomeGestureScene()), artHeight: double.NaN);
        freeChoice = ArtChoice("settings.position.free", ui.Text("appearance.free_move"), "settings.position.modes", ModeScene(new WelcomeMoveScene(true)), artHeight: double.NaN);
        notchChoice.Checked += async (_, _) => { if (!synchronizing) await Change(p => p with { DisplayMode = "notch" }); };
        freeChoice.Checked += async (_, _) => { if (!synchronizing) await Change(p => p with { DisplayMode = "floating" }); };
        editors.Add(notchChoice); editors.Add(freeChoice);
        var reset = positionReset = new Button { Content = ui.Text("appearance.position_reset"), VerticalAlignment = VerticalAlignment.Center };
        Identify(reset, "settings.position.reset", ui.Text("appearance.position_reset"));
        reset.Click += async (_, _) => await Change(p => p with { IslandPlacement = null, Position = "center", PositionChosen = false, DisplayMode = "floating" });
        editors.Add(reset);
        positionRow = InfoRow(ui.Text("appearance.free_move_detail"), reset);
        displayChoice = new ComboBox { VerticalAlignment = VerticalAlignment.Center, MinWidth = 150, MaxWidth = 270 };
        Identify(displayChoice, "settings.position.display", ui.Text("settings.display_picker")); editors.Add(displayChoice);
        displayChoice.DropDownOpened += (_, _) => appearanceDisplays.Refresh();
        displayChoice.SelectionChanged += async (_, _) =>
        {
            if (synchronizing || displayChoice.SelectedItem is not ComboBoxItem { Tag: DisplayOption option, IsEnabled: true }) return;
            await Change(p => option.Monitor?.Choose(p) ?? p with { DisplaySelection = option.Mode, DisplayID = "", DisplayName = "", DisplayX = 0, DisplayY = 0 });
        };
        var displayCaption = new StackPanel { VerticalAlignment = VerticalAlignment.Center }; displayCaption.Children.Add(Label(ui.Text("settings.display_picker")));
        displayStatus = Detail(""); displayStatus.MaxWidth = 230; Identify(displayStatus, "settings.position.display.status", ui.Text("settings.display_picker")); displayCaption.Children.Add(displayStatus);
        var fullscreen = Toggle("settings.fullscreen", null, "settings.position.fullscreen", out var full); fullscreenChoice = full;
        BindToggle(full, (p, value) => p with { ShowInFullscreen = value }); editors.Add(full);
        // Each display can keep its own Island or Free Move place.
        var perDisplay = Toggle("appearance.position_per_display", "windows.appearance.position_per_display_info", "settings.position.memory", out var perDisplaySwitch);
        perDisplayChoice = perDisplaySwitch; BindToggle(perDisplaySwitch, (p, value) => p with { IslandPositionPerDisplay = value }); editors.Add(perDisplaySwitch);
        var positionCard = Card(Pair(notchChoice, freeChoice), positionRow, Row(displayCaption, displayChoice), perDisplay, fullscreen);
        form.Children.Add(positionCard);
    }
    private void RefreshPosition()
    {
        RefreshDisplayChoices();
        if (fullscreenChoice != null) fullscreenChoice.IsChecked = session.Current.ShowInFullscreen;
        if (perDisplayChoice != null) perDisplayChoice.IsChecked = session.Current.IslandPositionPerDisplay;
        if (notchChoice == null || freeChoice == null || positionRow == null) return;
        bool attached = session.Current.DisplayMode == "notch";
        notchChoice.IsChecked = attached; freeChoice.IsChecked = !attached;
        positionRow.Visibility = attached ? Visibility.Collapsed : Visibility.Visible;
        // Nothing to return when the island already sits at the top center, as on the Mac.
        if (positionReset != null) positionReset.IsEnabled = !busy && (session.Current.IslandPlacement != null || session.Current.Position != "center");
    }
    private void OnAppearanceDisplaysChanged()
    {
        if (sourceClosed) return;
        bool previous = synchronizing; synchronizing = true;
        try { RefreshDisplayChoices(); }
        finally { synchronizing = previous; }
    }
    private void RefreshDisplayChoices()
    {
        if (displayChoice == null) return;
        var topology = appearanceDisplays.Current;
        if (!ReferenceEquals(displayItemsSource, topology))
        {
            displayChoice.Items.Clear(); displayItemsSource = topology;
            Add(ui.Text("settings.main_display"), new("primary", null));
            foreach (var monitor in topology) Add(monitor.Name + " (" + (monitor.Bounds.Right - monitor.Bounds.Left) + " × " + (monitor.Bounds.Bottom - monitor.Bounds.Top) + ")", new("specified", monitor));
        }
        var resolved = DisplaySelection.Resolve(topology, session.Current);
        var missing = displayChoice.Items.Cast<ComboBoxItem>().FirstOrDefault(value => value.Tag is DisplayOption { Mode: "missing" });
        if (missing != null) displayChoice.Items.Remove(missing);
        ComboBoxItem? selected;
        if (session.Current.DisplaySelection == "specified" && resolved.FellBack)
        {
            selected = Add(session.Current.DisplayName + " (" + ui.Text("windows.appearance.display_disconnected") + ")", new("missing", null));
            selected.IsEnabled = false;
        }
        else
        {
            string mode = session.Current.DisplaySelection == "automatic" ? "primary" : session.Current.DisplaySelection;
            selected = displayChoice.Items.Cast<ComboBoxItem>().FirstOrDefault(value => value.Tag is DisplayOption option
                && option.Mode == mode && (option.Mode != "specified" || option.Monitor == resolved.Display));
        }
        displayChoice.SelectedItem = selected;
        if (positionDisplayName != null)
        {
            positionDisplayName.Text = session.Current.IslandPositionPerDisplay && topology.Count > 1 && resolved.Display is { } shown ? ui.Text("appearance.position_display").Replace("%@", shown.Name, StringComparison.Ordinal) : "";
            positionDisplayName.Visibility = positionDisplayName.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
            System.Windows.Automation.AutomationProperties.SetName(positionDisplayName, positionDisplayName.Text);
        }
        if (displayStatus != null)
        {
            displayStatus.Text = topology.Count == 0 ? ui.Text("windows.appearance.display_unavailable")
                : resolved.FellBack ? ui.Text("windows.appearance.display_fallback") : "";
            displayStatus.Visibility = displayStatus.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        }
        ComboBoxItem Add(string text, DisplayOption option)
        {
            var item = new ComboBoxItem { Content = text, ContentTemplate = (DataTemplate)FindResource("SettingsChoiceText"), Tag = option };
            System.Windows.Automation.AutomationProperties.SetName(item, text); displayChoice.Items.Add(item); return item;
        }
    }
    /// The welcome guide's scene, scaled to the tile up to 240 wide, as on the Mac.
    private static Viewbox ModeScene(FrameworkElement scene) => new() { Child = scene, Stretch = Stretch.Uniform, MaxWidth = 240, HorizontalAlignment = HorizontalAlignment.Center };
}
