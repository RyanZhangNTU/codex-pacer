using System.Diagnostics;
using System.Linq;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;

namespace CodexPacer.Windows;

/// Shared by Position and the welcome guide. The registry watch belongs to the visible page.
internal sealed class TaskbarPromotionHint : Grid
{
    private readonly ITrayIconPromotionSource? source;
    private TrayIconPromotion? promotion;
    private TrayIcons? tray;
    private bool taskbar;
    private uint[] uids = [TaskbarLayout.PrimaryUid];

    internal TaskbarPromotionHint(UiText ui, string prefix, ITrayIconPromotionSource? source = null)
    {
        this.source = source;
        Visibility = Visibility.Collapsed; Margin = new Thickness(14, 10, 14, 10);
        ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto }); ColumnDefinitions.Add(new ColumnDefinition());
        var glyph = new IconGlyph { Symbol = "exclamationmark.triangle", Width = 16, Height = 16,
            VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, 2, 8, 0) };
        glyph.SetResourceReference(IconGlyph.InkProperty, "SettingsWarning"); Children.Add(glyph);
        var body = new StackPanel(); SetColumn(body, 1); Children.Add(body);
        string message = ui.Text("windows.taskbar_hidden"), label = ui.Text("windows.open_taskbar_settings");
        var text = new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap };
        text.SetResourceReference(TextBlock.ForegroundProperty, "SettingsPrimary"); body.Children.Add(text);
        var button = new Button { Content = label, HorizontalAlignment = HorizontalAlignment.Left, Margin = new Thickness(0, 6, 0, 0) };
        button.SetResourceReference(StyleProperty, "SettingsLink");
        button.Click += (_, _) =>
        {
            try { using var process = Process.Start(new ProcessStartInfo("ms-settings:taskbar") { UseShellExecute = true }); }
            catch (System.ComponentModel.Win32Exception) { }
        };
        body.Children.Add(button);
        GuideContent.Identify(this, prefix + ".taskbar_hidden", message);
        AutomationProperties.SetLiveSetting(this, AutomationLiveSetting.Polite);
        GuideContent.Identify(button, prefix + ".taskbar_settings", label);
        Loaded += (_, _) => RefreshWatch();
        Unloaded += (_, _) => Stop();
    }

    internal void Refresh(DesktopPreferences preferences)
    {
        var next = TaskbarLayout.Icons(CompactBarSettings.Read(preferences.TaskbarConfiguration)).Select(icon => icon.Uid).ToArray();
        if (!uids.SequenceEqual(next)) { uids = next; SetWatchedIcons(); }
        taskbar = preferences.TaskbarMode; RefreshWatch();
    }

    private void RefreshWatch()
    {
        if (!taskbar || !IsLoaded) { Stop(); return; }
        if (promotion != null) return;
        if (source == null && !System.OperatingSystem.IsWindowsVersionAtLeast(10, 0, 22000)) return;
        tray = (Application.Current as App)?.Tray;
        if (tray != null) tray.IconsChanged += SetWatchedIcons;
        var host = tray;
        promotion = new(action => _ = Dispatcher.InvokeAsync(action), source, placement: source == null && host != null ? host.Placement : null);
        promotion.Changed += UpdateVisibility; SetWatchedIcons();
        UpdateVisibility();
    }

    private void UpdateVisibility() => Visibility = promotion?.Visibility == TrayIconVisibility.Hidden ? Visibility.Visible : Visibility.Collapsed;
    private void SetWatchedIcons() => promotion?.SetIcons(tray?.RegisteredIds ?? (Application.Current is App ? [] : uids));
    private void Stop()
    {
        if (tray != null) tray.IconsChanged -= SetWatchedIcons;
        tray = null; promotion?.Dispose(); promotion = null; UpdateVisibility();
    }
}
