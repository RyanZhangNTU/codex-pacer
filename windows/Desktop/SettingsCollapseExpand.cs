using System;
using System.Collections.Generic;
using System.IO;
using System.Threading.Tasks;
using System.Windows.Automation;
using System.Windows;
using System.Windows.Controls;

namespace CodexPacer.Windows;

internal sealed partial class SettingsWindow
{
    private CollapseExpandControls? collapseControls;
    private CollapseExpandPreview? collapsePreview;
    private ComboBox? retention;

    private void ClearCollapseExpand()
    {
        collapsePreview?.Dispose(); collapsePreview = null; collapseControls = null; retention = null;
    }
    private void UpdateCollapseExpandMotion() =>
        collapsePreview?.SetMotion(!session.Current.TaskbarMode && IsVisible && WindowState != WindowState.Minimized, appearance.Current.Animations);

    private void BuildCollapseExpand()
    {
        if (!session.Current.TaskbarMode)
        {
            collapsePreview = new() { Margin = new Thickness(0, 0, 0, 22) }; form.Children.Add(collapsePreview);
        }
        collapseControls = new(ui, "settings.collapseExpand", editors, () => !synchronizing && !busy, edit => Change(edit));
        var picker = new ComboBox { SelectedValuePath = "Tag" };
        retention = picker; Identify(picker, "settings.collapseExpand.retention", ui.Text("reminders.retention")); editors.Add(picker);
        foreach (var (minutes, key) in new[] { (5, "settings.five_minutes"), (15, "settings.fifteen_minutes"), (30, "settings.thirty_minutes"),
            (60, "settings.one_hour"), (240, "settings.four_hours"), (0, "settings.until_clicked") })
            picker.Items.Add(new ComboBoxItem { Tag = minutes, Content = ui.Text(key) });
        picker.SelectionChanged += async (_, _) =>
        {
            if (!synchronizing && picker.IsEnabled && picker.SelectedValue is int minutes) await Change(p => p with { RetentionMinutes = minutes });
        };
        var card = Card([.. collapseControls.Rows, InfoRow(ui.Text("reminders.retention"), picker)]);
        Identify(card, "settings.collapseExpand.card", PaneTitle("collapseExpand")); form.Children.Add(card);
        RefreshCollapseExpand(); UpdateCollapseExpandMotion();
        if (!session.Current.TaskbarMode) _ = LoadCollapseExpandAlert(guideRevision);
    }

    private async Task LoadCollapseExpandAlert(int revision)
    {
        bool Current() => !sourceClosed && revision == guideRevision && activePane == "collapseExpand";
        GuideCatalog catalog;
        try
        {
            var timeout = TimeSpan.FromSeconds(20);
            await sourceReady.WaitAsync(timeout);
            if (!Current() || (engine ?? ShellProjection.Client) is not { } client) return;
            var request = new GuideRequest(Version, session.Current.WhatsNewVersion, session.Current.WelcomeGuideVersion,
                ui.Language, demo, true, false, false, CollapseExpand: true);
            catalog = await client.QueryAsync<GuideCatalog>("guidePages", new { shell = new { guide = request } }, timeout);
        }
        catch (Exception error) when (error is EngineCommandException or IOException or InvalidDataException or OperationCanceledException or TimeoutException or ObjectDisposedException)
        { return; }
        if (Current() && catalog is { CollapseExpandAlert: { } alert, AlertPalette: { } palette }) collapsePreview?.SetSample(alert, palette);
    }
    private void RefreshCollapseExpand()
    {
        if (collapseControls != null)
        {
            bool taskbar = session.Current.TaskbarMode;
            SetSubtitle(taskbar ? "windows.taskbar_collapse_subtitle" : "collapse_expand.subtitle");
            bool canHide = collapseControls.Refresh(session.Current);
            if (collapsePreview != null)
            {
                collapsePreview.Visibility = taskbar ? Visibility.Collapsed : Visibility.Visible;
                if (!taskbar) collapsePreview.Refresh(session.Current, canHide);
            }
            UpdateCollapseExpandMotion();
        }
        if (retention != null) retention.SelectedValue = session.Current.RetentionMinutes;
    }
}

internal sealed class CollapseExpandControls
{
    private readonly Dictionary<string, RadioButton> hideModes = new(), expandModes = new();
    private readonly Border hideTrack;
    private readonly TextBlock islandOnly;
    private readonly CheckBox popups;
    private readonly NativeLayout geometry = new(Path.Combine(AppContext.BaseDirectory, "Engine"));
    internal Grid[] Rows { get; }

    internal CollapseExpandControls(UiText ui, string prefix, List<FrameworkElement> editors, Func<bool> canEdit,
        Func<Func<DesktopPreferences, DesktopPreferences>, Task> change)
    {
        string hideId = prefix + ".hide", expandId = prefix + ".expand", popupId = prefix + ".popups";
        hideTrack = SettingsWindow.SegmentChoices(ui, editors, canEdit, hideId, "show_expand.hide", hideModes,
            [("never", "show_expand.never"), ("idle", "show_expand.idle"), ("always", "show_expand.always")],
            mode => change(p => p with { IslandHideMode = mode }));
        islandOnly = new TextBlock { Text = ui.Text("show_expand.island_only"), FontSize = 11.5, TextWrapping = TextWrapping.Wrap };
        islandOnly.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary");
        var expand = SettingsWindow.SegmentChoices(ui, editors, canEdit, expandId, "main.panel.expand", expandModes,
            [("hover", "main.panel.expand.hover"), ("click", "main.panel.expand.click")], mode => change(p => p with { IslandExpandMode = mode }));
        popups = new CheckBox { HorizontalAlignment = HorizontalAlignment.Right };
        popups.SetResourceReference(FrameworkElement.StyleProperty, "SettingsSwitch");
        AutomationProperties.SetAutomationId(popups, popupId); AutomationProperties.SetName(popups, ui.Text("show_expand.popups"));
        editors.Add(popups);
        RoutedEventHandler changed = async (_, _) =>
        {
            bool on = popups.IsChecked == true;
            if (canEdit()) await change(p => p with { IslandAlertPopups = on });
        };
        popups.Checked += changed; popups.Unchecked += changed;
        Rows = [SettingsWindow.InfoRow(ui, ui.Text("show_expand.hide"), hideTrack, ui.Text("show_expand.hide_info"), islandOnly, hideId),
            SettingsWindow.InfoRow(ui, ui.Text("main.panel.expand"), expand),
            SettingsWindow.InfoRow(ui, ui.Text("show_expand.popups"), popups, ui.Text("show_expand.popups_info"), id: popupId)];
    }

    internal bool Refresh(DesktopPreferences p)
    {
        Rows[0].Visibility = Rows[1].Visibility = p.TaskbarMode ? Visibility.Collapsed : Visibility.Visible;
        var dock = p.IslandPlacement?.Edge ?? IslandLayout.LegacyDock(p.PositionIndex);
        bool canHide = !p.TaskbarMode && geometry.CanHide(p.DisplayMode == "notch" ? null : dock);
        hideTrack.IsEnabled = canHide;
        islandOnly.Visibility = canHide ? Visibility.Collapsed : Visibility.Visible;
        foreach (var (mode, choice) in hideModes) choice.IsChecked = mode == p.IslandHideMode;
        foreach (var (mode, choice) in expandModes) choice.IsChecked = mode == p.IslandExpandMode;
        popups.IsChecked = p.IslandAlertPopups;
        return canHide;
    }
}
