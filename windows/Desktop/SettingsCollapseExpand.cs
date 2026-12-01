using System;
using System.Collections.Generic;
using System.IO;
using System.Windows;
using System.Windows.Controls;

namespace CodexPacer.Windows;

internal sealed partial class SettingsWindow
{
    private readonly Dictionary<string, RadioButton> hideModes = new(), expandModes = new();
    private Border? hideModeTrack;
    private NativeLayout? collapseGeometry;
    private TextBlock? islandOnly;
    private CheckBox? alertPopups;
    private ComboBox? retention;

    private void ClearCollapseExpand()
    {
        hideModes.Clear(); expandModes.Clear(); hideModeTrack = null;
        islandOnly = null; alertPopups = null; retention = null;
    }

    private void BuildCollapseExpand()
    {
        SetSubtitle("collapse_expand.subtitle");
        const string hideId = "settings.collapseExpand.hide", expandId = "settings.collapseExpand.expand";
        hideModeTrack = SegmentChoices(hideId, "show_expand.hide", hideModes,
            [("never", "show_expand.never"), ("idle", "show_expand.idle"), ("always", "show_expand.always")],
            mode => Change(p => p with { IslandHideMode = mode }));
        islandOnly = Detail(ui.Text("show_expand.island_only"));
        var hide = InfoRow(ui.Text("show_expand.hide"), hideModeTrack, ui.Text("show_expand.hide_info"), islandOnly, hideId);
        var expand = SegmentChoices(expandId, "main.panel.expand", expandModes,
            [("hover", "main.panel.expand.hover"), ("click", "main.panel.expand.click")], mode => Change(p => p with { IslandExpandMode = mode }));
        var popups = Toggle("show_expand.popups", "show_expand.popups_info", "settings.collapseExpand.popups", out var toggle);
        alertPopups = toggle; editors.Add(toggle); BindToggle(toggle, (p, on) => p with { IslandAlertPopups = on });

        var picker = new ComboBox { SelectedValuePath = "Tag" };
        retention = picker; Identify(picker, "settings.collapseExpand.retention", ui.Text("reminders.retention")); editors.Add(picker);
        foreach (var (minutes, key) in new[] { (5, "settings.five_minutes"), (15, "settings.fifteen_minutes"), (30, "settings.thirty_minutes"),
            (60, "settings.one_hour"), (240, "settings.four_hours"), (0, "settings.until_clicked") })
            picker.Items.Add(new ComboBoxItem { Tag = minutes, Content = ui.Text(key) });
        picker.SelectionChanged += async (_, _) =>
        {
            if (!synchronizing && picker.IsEnabled && picker.SelectedValue is int minutes) await Change(p => p with { RetentionMinutes = minutes });
        };
        var card = Card(hide, InfoRow(ui.Text("main.panel.expand"), expand), popups, InfoRow(ui.Text("reminders.retention"), picker));
        Identify(card, "settings.collapseExpand.card", PaneTitle("collapseExpand")); form.Children.Add(card);
    }

    private void RefreshCollapseExpand()
    {
        if (hideModeTrack == null) return;
        var p = session.Current;
        var dock = p.IslandPlacement?.Edge ?? IslandLayout.LegacyDock(p.PositionIndex);
        collapseGeometry ??= new NativeLayout(Path.Combine(AppContext.BaseDirectory, "Engine"));
        hideModeTrack.IsEnabled = collapseGeometry.CanHide(p.DisplayMode == "notch" ? null : dock);
        islandOnly!.Visibility = hideModeTrack.IsEnabled ? Visibility.Collapsed : Visibility.Visible;
        foreach (var (mode, choice) in hideModes) choice.IsChecked = mode == p.IslandHideMode;
        foreach (var (mode, choice) in expandModes) choice.IsChecked = mode == p.IslandExpandMode;
        alertPopups!.IsChecked = p.IslandAlertPopups; retention!.SelectedValue = p.RetentionMinutes;
    }
}
