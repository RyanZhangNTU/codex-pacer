using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text.Json;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Shapes;

namespace CodexPacer.Windows;

internal sealed partial class SettingsWindow
{
    private string? sidebarCodexKey;
    private CodexSourceReport? sidebarCodexReport;
    private bool sidebarCodexPending;
    private string? dismissedUpdate;

    private sealed record AttentionItem(string Id, string Title, string Detail, string Action, Func<Task> Perform);

    internal string[] EnabledProviders()
    {
        var snapshot = engine?.LatestSnapshot;
        if (snapshot?.Modules is { } modules) return modules.Where(module => module.Enabled).Select(module => module.Provider).Distinct().ToArray();
        return snapshot?.QuotaDashboard?.Providers.Select(value => value.Provider).ToArray() ?? [];
    }

    /// Remote's problems are its hosts': each module's own tasks show on its page.
    private static int RemoteProblems(EngineSnapshot snapshot) =>
        snapshot.Connections is { } page ? page.Hosts.Count(host => host.Modules.Any(value => value.Tone == "warning")) : 0;

    /// What needs the user, with the one action that fixes it. The sidebar's
    /// amber dots and Overview's card read the same list, as on the Mac.
    private List<AttentionItem> AttentionItems()
    {
        var items = new List<AttentionItem>(); var snapshot = engine?.LatestSnapshot;
        if (snapshot == null || engine == null || providerConnectionClosed || engine.IsConnectionClosed) return items;
        var enabled = EnabledProviders();
        // Each module whose task monitoring needs the user, in the words of its page's first row.
        foreach (var module in snapshot.Modules ?? [])
        {
            if (!module.Enabled || snapshot.Demo || module.Monitoring is not { Tone: "attention" } monitoring) continue;
            string provider = module.Provider;
            string detail = monitoring.Detail ?? (provider == "codex" && monitoring.State == "notFound" ? sidebarCodexReport?.ExecutableIssue : null) ?? "";
            items.Add(new(provider, PaneTitle(provider) + " · " + monitoring.Text, detail, ui.Text("main.overview.open"), () => NavigateAsync(provider)));
        }
        // Codex signs in in Codex; its page says how.
        if (enabled.Contains("codex") && !snapshot.Demo && snapshot.Modules?.FirstOrDefault(value => value.Provider == "codex")?.Account is { State: "signedOut" } account
            && !items.Any(value => value.Id == "codex"))
            items.Add(new("codex", "Codex · " + account.Text, account.Detail ?? "", ui.Text("main.overview.open"), () => NavigateAsync("codex")));
        if (enabled.Contains("claude"))
        {
            string? key = snapshot.ClaudeConnection?.State == "workspaceNeeded" ? "claude.account.workspace_needed"
                : snapshot.ClaudeConnection?.State == "signedOut" ? "claude.account.signed_out" : null;
            if (key != null && !items.Any(value => value.Id == "claude"))
                items.Add(new("claude", "Claude · " + ui.Text(key), ui.Text("main.attention.quota_waits"),
                    ui.Text(key == "claude.account.workspace_needed" ? "claude.quota.choose_workspace" : "claude.quota.connect"),
                    () => GuideProviderActionAsync("claude")));
        }
        // A module whose app must still trust Pacer's progress tool, or that lost it.
        foreach (var module in snapshot.Modules ?? [])
        {
            // One line per module: its task monitoring or account comes first.
            if (!module.Enabled || !HarnessPane(module.Provider) || module.ProgressGuide is not { Attention: true, Summary: string summary } guide
                || items.Any(value => value.Id == module.Provider)) continue;
            string detail = guide.Steps.FirstOrDefault(step => step.State == "current")?.Title ?? guide.Line ?? "";
            string provider = module.Provider;
            items.Add(new(provider, module.ProgressAttentionTitle(summary), detail, ui.Text("main.overview.open"), () => NavigateAsync(provider)));
        }
        int problems = RemoteProblems(snapshot);
        if (problems > 0)
            items.Add(new("remote", ui.Text("main.pane.remote"), ui.Text(problems == 1 ? "connections.summary.retrying_one" : "connections.summary.retrying").Replace("%ld", problems.ToString(CultureInfo.InvariantCulture), StringComparison.Ordinal),
                ui.Text("main.overview.open"), () => NavigateAsync("remote")));
        return items;
    }

    /// Codex's CLI check runs once per source change so the sidebar and Overview
    /// can say when it is missing without opening the Codex page.
    private void EnsureCodexCheck()
    {
        if (engine == null || sourceClosed || sidebarCodexPending || !EnabledProviders().Contains("codex")) return;
        string key = session.Current.CodexExecutable + "\0" + session.Current.CodexHome;
        if (key == sidebarCodexKey) return;
        sidebarCodexKey = key; sidebarCodexPending = true;
        _ = Check();
        async Task Check()
        {
            try
            {
                await sourceReady;
                if (sourceClosed) return;
                sidebarCodexReport = await engine.QueryAsync<CodexSourceReport>("inspectCodexSource", new { codexExecutable = session.Current.CodexExecutable, codexHome = session.Current.CodexHome });
            }
            catch (Exception error) when (error is System.IO.IOException or OperationCanceledException or InvalidOperationException) { sidebarCodexReport = null; }
            finally { sidebarCodexPending = false; if (!sourceClosed) { RefreshSidebar(); RefreshOverview(); } }
        }
    }

    private StackPanel? overviewBanners;
    private string? bannersKey;

    internal StackPanel OverviewBanners()
    {
        overviewBanners = new StackPanel();
        bannersKey = null;
        RefreshOverviewBanners();
        return overviewBanners;
    }

    private void ClearBanners()
    {
        overviewBanners = null;
        bannersKey = null;
        bannerStatus = null; bannerProgress = null;
        bannerNotes = bannerInstall = bannerCancel = bannerLater = bannerWays = null;
    }

    private void RefreshOverviewBanners()
    {
        if (overviewBanners == null) return;
        var snapshot = engine?.LatestSnapshot;
        bool closed = providerConnectionClosed || engine?.IsConnectionClosed != false;
        var attention = AttentionItems();
        string? update = updater?.CurrentOffer?.Version;
        string key = JsonSerializer.Serialize(new { snapshot?.CodexHooks, closed, update, dismissedUpdate,
            attention = attention.Select(value => new { value.Id, value.Title, value.Detail, value.Action }),
            downloading = inlineDownload != null, checkFailed = CheckFailureBannerShown(update) });
        if (key == bannersKey) return;
        bannersKey = key;
        editors.RemoveAll(editor => editor.IsDescendantOf(overviewBanners));
        foreach (UIElement child in overviewBanners.Children) PageAccessibility.Retire(child);
        overviewBanners.Children.Clear();
        codexCompactionHint = null;
        if (update != null && (update != (dismissedUpdate ?? updater?.DismissedBanner) || inlineDownload != null)) overviewBanners.Children.Add(UpdateBanner(update));
        else if (CheckFailureBannerShown(update)) overviewBanners.Children.Add(CheckFailureBanner());
        if (attention.Count > 0) overviewBanners.Children.Add(AttentionCard(attention));
        if (!closed && CodexCompactionHint.Shows(snapshot?.CodexHooks))
        {
            // A card of its own, as the Mac's Overview shows it.
            var hint = CompactionHint(); hint.Margin = new Thickness(14, 11, 14, 11); hint.Update(snapshot?.CodexHooks);
            overviewBanners.Children.Add(Card(hint));
        }
    }

    /// A found version, with the existing install flow behind Update and Restart.
    private Border UpdateBanner(string version)
    {
        var grid = new Grid(); grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto }); grid.ColumnDefinitions.Add(new ColumnDefinition()); grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var icon = AppIcon(32); icon.Margin = new Thickness(0, 0, 12, 0); grid.Children.Add(icon);
        var text = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        text.Children.Add(Label(ui.Text("main.update.banner").Replace("%@", version, StringComparison.Ordinal), 13, FontWeights.SemiBold));
        var detail = Detail(ui.Text("main.update.banner_detail")); detail.FontSize = 11.5; text.Children.Add(detail);
        bannerStatus = detail;
        bannerProgress = new ProgressBar { Style = (Style)FindResource("SettingsProgressBar"), Maximum = 1, MaxWidth = 240, Height = 4, Margin = new Thickness(0, 6, 0, 0), HorizontalAlignment = HorizontalAlignment.Left, Visibility = Visibility.Collapsed };
        text.Children.Add(bannerProgress);
        Grid.SetColumn(text, 1); grid.Children.Add(text);
        var actions = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        // Its notes, as on the Mac, while nothing is downloading.
        bannerNotes = new Button { Content = ui.Text("main.update.notes"), Margin = new Thickness(0, 0, 8, 0) };
        Identify(bannerNotes, "settings.overview.update_notes", ui.Text("main.update.notes")); bannerNotes.Click += ReadUpdateNotes;
        actions.Children.Add(bannerNotes);
        // After a failed download, the other places to get the installer, in Help & Updates.
        bannerWays = new Button { Content = ui.Text("update.failure.show_ways"), Margin = new Thickness(0, 0, 8, 0), Visibility = Visibility.Collapsed };
        Identify(bannerWays, "settings.overview.update_download_ways", ui.Text("update.failure.show_ways")); bannerWays.Click += (_, _) => _ = NavigateAsync("about");
        actions.Children.Add(bannerWays);
        var install = new Button { Content = ui.Text("main.update.install"), Style = (Style)FindResource("SettingsProminentButton") };
        Identify(install, "settings.overview.update", ui.Text("main.update.install")); bannerInstall = install;
        // One click downloads, installs and restarts right here, with its progress in the banner, as on the Mac.
        install.Click += async (_, _) => await InstallInlineAsync();
        actions.Children.Add(install);
        bannerCancel = new Button { Content = ui.Text("common.cancel"), Visibility = Visibility.Collapsed };
        Identify(bannerCancel, "settings.overview.update_cancel", ui.Text("common.cancel")); bannerCancel.Click += (_, _) => inlineDownload?.Cancel();
        actions.Children.Add(bannerCancel);
        var glyph = new IconGlyph { Symbol = "xmark", Width = 11, Height = 11 }; glyph.SetResourceReference(IconGlyph.InkProperty, "SettingsSecondary");
        var later = new Button { Style = (Style)FindResource("SettingsSidebarButton"), Width = 24, Height = 24, Padding = new Thickness(0), Content = glyph, Margin = new Thickness(8, 0, 0, 0), ToolTip = ui.Text("main.update.later") };
        Identify(later, "settings.overview.update_later", ui.Text("main.update.later"));
        later.Click += (_, _) => { dismissedUpdate = version; if (updater != null) updater.DismissedBanner = version; RefreshOverview(); };
        bannerLater = later; actions.Children.Add(later);
        Grid.SetColumn(actions, 2); grid.Children.Add(actions);
        var card = new Border { CornerRadius = new CornerRadius(14), BorderThickness = new Thickness(1), Padding = new Thickness(16, 12, 16, 12), Margin = new Thickness(0, 0, 0, 22), Child = grid };
        card.SetResourceReference(Border.BackgroundProperty, "SettingsCard"); card.SetResourceReference(Border.BorderBrushProperty, "SettingsCardBorder");
        RefreshBanner(); return card;
    }
    /// Every failed check, scheduled ones included, shows until it is closed or a check succeeds.
    private bool CheckFailureBannerShown(string? update) => update == null && updater?.CheckFailed == true && updater.Status.Available
        && !updater.Status.Busy && (dismissedCheckFailure ?? updater.DismissedFailure)?.ToUnixTimeSeconds() != updater.LastCheck?.ToUnixTimeSeconds();
    /// A check that could not reach GitHub, with the way to the other places to get Pacer.
    private Border CheckFailureBanner()
    {
        var grid = new Grid(); grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto }); grid.ColumnDefinitions.Add(new ColumnDefinition()); grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var icon = GuideArt.Tile("network.slash", Color.FromRgb(0xF2, 0xA5, 0x3A), 30); icon.Margin = new Thickness(0, 0, 12, 0); icon.VerticalAlignment = VerticalAlignment.Center; grid.Children.Add(icon);
        var text = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        text.Children.Add(Label(ui.Text("update.failure.banner_check"), 13, FontWeights.SemiBold));
        var detail = Detail(ui.Text("update.failure.banner_check_detail")); detail.FontSize = 11.5; text.Children.Add(detail);
        Grid.SetColumn(text, 1); grid.Children.Add(text);
        var actions = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        var ways = new Button { Content = ui.Text("update.failure.show_ways") };
        Identify(ways, "settings.overview.update_ways", ui.Text("update.failure.show_ways"));
        ways.Click += (_, _) => _ = NavigateAsync("about");
        actions.Children.Add(ways);
        var glyph = new IconGlyph { Symbol = "xmark", Width = 11, Height = 11 }; glyph.SetResourceReference(IconGlyph.InkProperty, "SettingsSecondary");
        var close = new Button { Style = (Style)FindResource("SettingsSidebarButton"), Width = 24, Height = 24, Padding = new Thickness(0), Content = glyph, Margin = new Thickness(8, 0, 0, 0), ToolTip = ui.Text("main.update.later") };
        Identify(close, "settings.overview.update_failure_close", ui.Text("main.update.later"));
        close.Click += (_, _) => { dismissedCheckFailure = updater?.LastCheck; if (updater != null) updater.DismissedFailure = updater.LastCheck; RefreshOverview(); };
        actions.Children.Add(close);
        Grid.SetColumn(actions, 2); grid.Children.Add(actions);
        var card = new Border { CornerRadius = new CornerRadius(14), BorderThickness = new Thickness(1), Padding = new Thickness(16, 12, 16, 12), Margin = new Thickness(0, 0, 0, 22), Child = grid };
        card.SetResourceReference(Border.BackgroundProperty, "SettingsCard"); card.SetResourceReference(Border.BorderBrushProperty, "SettingsCardBorder");
        Identify(card, "settings.overview.update_failure", ui.Text("update.failure.banner_check"));
        return card;
    }
    private TextBlock? bannerStatus;
    private ProgressBar? bannerProgress;
    private Button? bannerNotes, bannerInstall, bannerCancel, bannerLater, bannerWays;
    /// The banner's line and buttons follow the same download as Help & Updates' card.
    private void RefreshBanner()
    {
        if (bannerStatus == null || bannerProgress == null) return;
        bool downloading = inlineDownload != null;
        bannerStatus.Text = downloading && inlineFraction is { } fraction
            ? ui.Text("main.update.downloading_percent").Replace("%@", ((int)Math.Floor(fraction * 100)).ToString(CultureInfo.CurrentCulture), StringComparison.Ordinal).Replace("%%", "%", StringComparison.Ordinal)
            : inlineUpdateText ?? ui.Text("main.update.banner_detail");
        bannerStatus.SetResourceReference(TextBlock.ForegroundProperty, inlineUpdateFailed ? "SettingsWarning" : "SettingsSecondary");
        bannerProgress.Visibility = downloading ? Visibility.Visible : Visibility.Collapsed;
        bannerProgress.IsIndeterminate = downloading && inlineFraction == null; if (inlineFraction is { } value) bannerProgress.Value = value;
        if (bannerNotes != null) bannerNotes.Visibility = downloading ? Visibility.Collapsed : Visibility.Visible;
        if (bannerWays != null) bannerWays.Visibility = inlineDownloadFailed && !downloading ? Visibility.Visible : Visibility.Collapsed;
        if (bannerInstall != null)
        {
            bannerInstall.Visibility = downloading ? Visibility.Collapsed : Visibility.Visible;
            bannerInstall.IsEnabled = updater?.Status is { Available: true, Busy: false } && !busy && !session.RequiresRestart;
        }
        if (bannerCancel != null) bannerCancel.Visibility = downloading ? Visibility.Visible : Visibility.Collapsed;
        // Closing waits until the install finishes, as on the Mac.
        if (bannerLater != null) bannerLater.Visibility = downloading ? Visibility.Collapsed : Visibility.Visible;
    }

    private Border AttentionCard(IReadOnlyList<AttentionItem> items)
    {
        var amber = Color.FromRgb(255, 189, 97);
        var list = new StackPanel();
        for (int index = 0; index < items.Count; index++)
        {
            var item = items[index];
            if (index > 0) list.Children.Add(new Border { Height = 1, Background = new SolidColorBrush(Color.FromArgb(41, amber.R, amber.G, amber.B)) });
            var row = new Grid { Margin = new Thickness(0, 11, 0, 11) };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto }); row.ColumnDefinitions.Add(new ColumnDefinition()); row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            var mark = new IconGlyph { Symbol = "exclamationmark.circle", Width = 18, Height = 18, Margin = new Thickness(0, 0, 12, 0), VerticalAlignment = VerticalAlignment.Center };
            mark.SetResourceReference(IconGlyph.InkProperty, "SettingsWarning"); row.Children.Add(mark);
            var text = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
            text.Children.Add(Label(item.Title, 13, FontWeights.SemiBold)); var detail = Detail(item.Detail); detail.FontSize = 11.5; text.Children.Add(detail);
            Grid.SetColumn(text, 1); row.Children.Add(text);
            var action = new Button { Content = item.Action, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(8, 0, 0, 0),
                IsEnabled = !busy && !session.RequiresRestart };
            Identify(action, "settings.overview.attention." + item.Id, item.Title + " · " + item.Action); editors.Add(action);
            action.Click += async (_, _) =>
            {
                try { await sourceReady; if (!sourceClosed) await item.Perform(); }
                catch (Exception error) when (ProviderLoginWindow.Recoverable(error) || error is EngineCommandException) { ShowIssue("windows.connection.refresh_failed"); }
            };
            Grid.SetColumn(action, 2); row.Children.Add(action);
            AutomationProperties.SetName(row, item.Title + " " + item.Detail);
            list.Children.Add(row);
        }
        return new Border { CornerRadius = new CornerRadius(14), BorderThickness = new Thickness(1), Padding = new Thickness(16, 0, 16, 0), Margin = new Thickness(0, 0, 0, 22),
            Background = new SolidColorBrush(Color.FromArgb(20, amber.R, amber.G, amber.B)), BorderBrush = new SolidColorBrush(Color.FromArgb(64, amber.R, amber.G, amber.B)), Child = list };
    }

}
