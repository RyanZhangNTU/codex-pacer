using System;
using System.Collections.Generic;
using System.IO;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;

namespace CodexPacer.Windows;

internal sealed partial class SettingsWindow
{
    private CollapseExpandControls? collapseControls;
    private StackPanel? collapseSection;
    private CollapseExpandPreview? collapsePreview;

    private void ClearCollapseExpand()
    {
        collapsePreview?.Dispose(); collapsePreview = null; collapseControls = null; collapseSection = null;
    }
    private void UpdateCollapseExpandMotion()
    {
        if (collapsePreview is { } preview)
            preview.SetMotion(preview.IsVisible && WindowState != WindowState.Minimized, appearance.Current.Animations);
    }

    private void BuildCollapseExpand()
    {
        collapseControls = new(ui, "settings.position", editors, () => !synchronizing && !busy, edit => Change(edit));
        collapseSection = new StackPanel { Visibility = Visibility.Collapsed };
        string title = ui.Text("show_expand.collapse_expand");
        collapseSection.Children.Add(SectionTitle(title));
        var card = Card(collapseControls.Rows);
        Identify(card, "settings.position.collapseExpand", title);
        collapseSection.Children.Add(card);
        form.Children.Add(collapseSection);
    }

    private async Task LoadCollapseExpandAlert(int revision)
    {
        bool Current() => !sourceClosed && revision == guideRevision && activePane == "position";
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
        if (collapseControls == null || collapseSection == null) return;
        if (session.Current.TaskbarMode)
        {
            collapseSection.Visibility = Visibility.Collapsed;
            return;
        }
        // Defer the native preview and its sample until the first island mode on this page.
        if (collapsePreview == null)
        {
            collapsePreview = new();
            Identify(collapsePreview, "settings.position.preview", "");
            collapsePreview.IsVisibleChanged += (_, _) => UpdateCollapseExpandMotion();
            collapseSection.Children.Add(collapsePreview);
            _ = LoadCollapseExpandAlert(guideRevision);
        }
        bool canHide = collapseControls.Refresh(session.Current);
        collapsePreview.Refresh(session.Current, canHide);
        collapseSection.Visibility = Visibility.Visible;
    }
}

internal sealed class CollapseExpandControls
{
    private readonly Dictionary<string, RadioButton> hideModes = new(), expandModes = new();
    private readonly Border hideTrack;
    private readonly TextBlock islandOnly;
    private readonly NativeLayout geometry = new(Path.Combine(AppContext.BaseDirectory, "Engine"));
    internal Grid[] Rows { get; }

    internal CollapseExpandControls(UiText ui, string prefix, List<FrameworkElement> editors, Func<bool> canEdit,
        Func<Func<DesktopPreferences, DesktopPreferences>, Task> change)
    {
        string hideId = prefix + ".hide", expandId = prefix + ".expand";
        hideTrack = SettingsWindow.SegmentChoices(ui, editors, canEdit, hideId, "show_expand.hide", hideModes,
            [("never", "show_expand.never"), ("idle", "show_expand.idle"), ("always", "show_expand.always")],
            mode => change(p => p with { IslandHideMode = mode }));
        islandOnly = new TextBlock { Text = ui.Text("show_expand.island_only"), FontSize = 11.5, TextWrapping = TextWrapping.Wrap };
        islandOnly.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary");
        var expand = SettingsWindow.SegmentChoices(ui, editors, canEdit, expandId, "main.panel.expand", expandModes,
            [("hover", "main.panel.expand.hover"), ("click", "main.panel.expand.click")], mode => change(p => p with { IslandExpandMode = mode }));
        Rows = [SettingsWindow.InfoRow(ui, ui.Text("show_expand.hide"), hideTrack, ui.Text("show_expand.hide_info"), islandOnly, hideId),
            SettingsWindow.InfoRow(ui, ui.Text("main.panel.expand"), expand)];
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
        return canHide;
    }
}
