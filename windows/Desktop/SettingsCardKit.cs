using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Shapes;

namespace CodexPacer.Windows;

/// The Mac main window's card pieces: gray section titles over rounded cards of
/// 44-point rows, explanations behind an ⓘ that opens under the row, status
/// rows with a colored dot, and folding rows.
internal sealed partial class SettingsWindow
{
    /// A small gray title over a card, like the Mac's section labels.
    private TextBlock SectionTitle(string text, double top = 0)
    {
        var title = Label(text, 12, FontWeights.SemiBold); title.Margin = new Thickness(4, top, 0, 8);
        title.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary");
        AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level2);
        return title;
    }

    /// A gray note under a card.
    private TextBlock CardFooter(string text)
    {
        var note = Detail(text); note.FontSize = 11.5; note.Margin = new Thickness(4, -14, 4, 22); return note;
    }

    /// One row: a title with an optional ⓘ, an optional line under it, then the
    /// row's own control at its end. The ⓘ opens the explanation under the row.
    private Grid InfoRow(string title, UIElement? trailing, string? info = null, TextBlock? detail = null, string? id = null, double minHeight = 44)
        => InfoRow(ui, title, trailing, info, detail, id, minHeight);

    internal static Grid InfoRow(UiText ui, string title, UIElement? trailing, string? info = null, TextBlock? detail = null, string? id = null, double minHeight = 44, Border? infoBox = null)
    {
        var row = new Grid { Margin = new Thickness(14, 0, 14, 0) };
        row.ColumnDefinitions.Add(new ColumnDefinition()); row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        // The minimum belongs to the title line, so a short row centers its content as on the Mac.
        row.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto, MinHeight = minHeight }); row.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        var text = new StackPanel { VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 8, 8, 8) };
        // A wrap panel lets a long title wrap in a narrow card instead of being clipped.
        var heading = new WrapPanel();
        var label = Label(title); label.TextWrapping = TextWrapping.Wrap; heading.Children.Add(label);
        text.Children.Add(heading);
        if (detail != null) { detail.Margin = new Thickness(0, 2, 0, 0); text.Children.Add(detail); }
        row.Children.Add(text);
        if (trailing is FrameworkElement end) { end.VerticalAlignment = VerticalAlignment.Center; Grid.SetColumn(end, 1); row.Children.Add(end); }
        else if (trailing != null) { Grid.SetColumn(trailing, 1); row.Children.Add(trailing); }
        if (info != null || infoBox != null)
        {
            var box = infoBox ?? InfoBox(info!); Grid.SetRow(box, 1); Grid.SetColumnSpan(box, 2); row.Children.Add(box);
            heading.Children.Add(InfoButton(ui, title, box, id));
            if (trailing != null && info != null) AutomationProperties.SetHelpText(trailing, info);
        }
        return row;
    }

    private Border SegmentChoices(string id, string titleKey, Dictionary<string, RadioButton> group,
        (string Value, string Key)[] options, Func<string, Task> edit, bool literal = false, bool count = false)
        => SegmentChoices(ui, editors, () => !synchronizing && !busy, id, titleKey, group, options, edit, literal, count);

    internal static Border SegmentChoices(UiText ui, List<FrameworkElement> editors, Func<bool> canEdit, string id, string titleKey,
        Dictionary<string, RadioButton> group, (string Value, string Key)[] options, Func<string, Task> edit, bool literal = false, bool count = false)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal };
        foreach (var (value, key) in options)
        {
            string text = count ? ui.Text("main.panel.spend_count").Replace("%ld", key, StringComparison.Ordinal) : literal ? key : ui.Text(key);
            var choice = new RadioButton { GroupName = id, Content = text };
            choice.SetResourceReference(StyleProperty, "SettingsSegmentChoice");
            Identify(choice, id + "." + value, text); editors.Add(choice); group[value] = choice; row.Children.Add(choice);
            choice.Checked += async (_, _) =>
            {
                if (!canEdit() || !choice.IsVisible || !choice.IsEnabled) return;
                await edit(value);
            };
        }
        var track = new Border { Child = row, Padding = new Thickness(2), CornerRadius = new CornerRadius(8), VerticalAlignment = VerticalAlignment.Center };
        track.SetResourceReference(Border.BackgroundProperty, "SettingsFill"); Identify(track, id, ui.Text(titleKey)); return track;
    }

    /// One row of the selected component's card, as the Mac's card rows: 8 above and below,
    /// at least 44 high, its content centered on the line.
    private static Border CompactInspectorRow(FrameworkElement content)
    {
        content.VerticalAlignment = VerticalAlignment.Center;
        return new Border { MinHeight = 44, Padding = new Thickness(14, 8, 14, 8), Child = content };
    }

    private StackPanel CompactSegmentOption(string title, CompactSegmentTrack track, string? hint)
    {
        var stack = new StackPanel();
        var label = Label(title, 13); label.TextWrapping = TextWrapping.Wrap; stack.Children.Add(label);
        if (hint != null) stack.Children.Add(Detail(hint));
        track.Margin = new Thickness(0, 6, 0, 0); stack.Children.Add(track);
        var first = track.FirstChoice;
        stack.Opacity = first.IsEnabled ? 1 : 0.5;
        first.IsEnabledChanged += (_, _) => stack.Opacity = first.IsEnabled ? 1 : 0.5;
        return stack;
    }

    private sealed class CompactSegmentTrack : Border
    {
        private readonly Grid segments = new();
        internal RadioButton FirstChoice => (RadioButton)segments.Children[0];

        internal CompactSegmentTrack()
        {
            Child = segments; CornerRadius = new CornerRadius(8); Padding = new Thickness(2);
            SetResourceReference(BackgroundProperty, "SettingsFill");
        }

        internal RadioButton AddChoice(SettingsWindow window, string group, string text)
        {
            var choice = new CompactSegmentChoice(window, group, text);
            Grid.SetColumn(choice, segments.ColumnDefinitions.Count);
            // Keep the column weights fixed when a different label becomes semibold.
            segments.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(choice.NaturalWidth, GridUnitType.Star) });
            segments.Children.Add(choice); return choice;
        }
    }

    private sealed class CompactSegmentChoice : RadioButton
    {
        private const double LabelSize = 12, Inset = 8;
        private readonly double regularWidth, semiboldWidth;
        internal double NaturalWidth => semiboldWidth + 2 * Inset;

        internal CompactSegmentChoice(SettingsWindow window, string group, string text)
        {
            Style = (Style)window.FindResource("SettingsSegmentChoice"); GroupName = group; Content = text;
            Padding = new Thickness(Inset, 0, Inset, 0); Opacity = 1; // The whole option dims together.
            // Let the template label inherit the button's fitted font size and weight.
            FontFamily = window.FontFamily; Resources[typeof(TextBlock)] = new Style(typeof(TextBlock));
            double WidthAt(FontWeight weight) => new FormattedText(text, PacerFonts.Culture(window), window.FlowDirection,
                new Typeface(window.FontFamily, FontStyles.Normal, weight, FontStretches.Normal), LabelSize, Brushes.Black,
                VisualTreeHelper.GetDpi(window).PixelsPerDip).WidthIncludingTrailingWhitespace;
            regularWidth = WidthAt(FontWeights.Normal); semiboldWidth = WidthAt(FontWeights.SemiBold);
        }

        protected override Size MeasureOverride(Size available)
        {
            // Reserve the template's one-point focus border on each side. Always scale from the full-size label.
            double textWidth = IsChecked == true ? semiboldWidth : regularWidth;
            double scale = textWidth > 0 ? Math.Clamp((available.Width - 2 * Inset - 2) / textWidth, 0.85, 1) : 1;
            if (FontSize != LabelSize * scale) FontSize = LabelSize * scale;
            return base.MeasureOverride(available);
        }
    }

    internal static Border InfoBox(string text)
    {
        var body = Label(text, 12); body.TextWrapping = TextWrapping.Wrap; body.LineHeight = 17;
        body.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary");
        var box = new Border { CornerRadius = new CornerRadius(8), Padding = new Thickness(11, 9, 11, 9), Margin = new Thickness(0, 0, 0, 10), Child = body, Visibility = Visibility.Collapsed };
        box.SetResourceReference(Border.BackgroundProperty, "SettingsInfoFill");
        return box;
    }

    /// The ⓘ beside a title; it shows or hides the explanation under the row.
    private Button InfoButton(string title, UIElement box, string? id) => InfoButton(ui, title, box, id);
    internal static Button InfoButton(UiText ui, string title, UIElement box, string? id)
    {
        var glyph = new IconGlyph { Symbol = "info.circle", Width = 14, Height = 14 };
        glyph.SetResourceReference(IconGlyph.InkProperty, "SettingsSecondary");
        var button = new Button { Width = 22, Height = 22, Padding = new Thickness(0), Margin = new Thickness(3, -2, 0, -2), Content = glyph, VerticalAlignment = VerticalAlignment.Center };
        button.SetResourceReference(StyleProperty, "SettingsSidebarButton");
        string name = ui.Text("main.info").Replace("%@", title, StringComparison.Ordinal);
        Identify(button, (id ?? "settings.row") + ".info", name);
        AutomationProperties.SetItemStatus(button, ui.Text("main.info_hidden"));
        button.Click += (_, _) => SetInfoShown(ui, button, box, box.Visibility != Visibility.Visible);
        return button;
    }

    /// A row that only reports: a colored dot and its state, then any action.
    private Grid StatusRow(string title, out Ellipse dot, out TextBlock state, UIElement? action = null, TextBlock? detail = null)
    {
        var trailing = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        dot = new Ellipse { Width = 7, Height = 7, Margin = new Thickness(0, 0, 7, 0), VerticalAlignment = VerticalAlignment.Center };
        dot.SetResourceReference(Shape.FillProperty, "SettingsSecondary");
        state = Label("", 12.5); state.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary");
        trailing.Children.Add(dot); trailing.Children.Add(state);
        if (action is FrameworkElement end) { end.Margin = new Thickness(8, 0, 0, 0); trailing.Children.Add(end); }
        return InfoRow(title, trailing, detail: detail);
    }

    /// Colors a status row: green when ready, amber when it needs the user, gray otherwise.
    private static void SetStatus(Ellipse? dot, TextBlock? state, string text, string tone)
    {
        if (state != null)
        {
            state.Text = text; AutomationProperties.SetName(state, text);
            state.SetResourceReference(TextBlock.ForegroundProperty, tone == "attention" ? "SettingsWarning" : "SettingsSecondary");
        }
        dot?.SetResourceReference(Shape.FillProperty, tone switch { "positive" => "SettingsSuccess", "attention" => "SettingsWarning", _ => "SettingsSecondary" });
    }

    /// A folding row: chevron, title and a summary (its Tag) at the end; its content follows while open.
    private Expander Disclosure(string title, UIElement content, bool expanded, string id)
    {
        var expander = new Expander { Header = title, Style = (Style)FindResource("SettingsDisclosure"), IsExpanded = expanded, Content = content };
        Identify(expander, id, title); return expander;
    }

    /// The page header for a service: its tile, name and detection line, a way
    /// back to automatic detection, and the module switch at the end.
    private Grid ProviderHeader(string provider, out TextBlock detection, out CheckBox module, out Button automatic)
    {
        var header = new Grid(); header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto }); header.ColumnDefinitions.Add(new ColumnDefinition()); header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var tile = ProviderIcon.Tile(provider, 40, PaneSymbol(provider));
        tile.Margin = new Thickness(0, 0, 14, 0);
        header.Children.Add(tile);
        var names = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        var title = Label(PaneTitle(provider), 22, FontWeights.Bold); AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level1); names.Children.Add(title);
        var line = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 3, 0, 0) };
        detection = Label("", 12.5); detection.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary"); line.Children.Add(detection);
        automatic = new Button { Content = ui.Text("provider.restore_automatic"), Style = (Style)FindResource("SettingsLink"), FontSize = 12.5, Margin = new Thickness(8, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center };
        line.Children.Add(automatic); names.Children.Add(line);
        Grid.SetColumn(names, 1); header.Children.Add(names);
        module = new CheckBox { Style = (Style)FindResource("SettingsSwitch"), VerticalAlignment = VerticalAlignment.Center };
        Grid.SetColumn(module, 2); header.Children.Add(module);
        return header;
    }

    private readonly System.Collections.Generic.Dictionary<string, (TextBlock Summary, Button Trend, Button Retry)> quotaRows = new();

    /// Shown in place of a service page's cards while its module is off.
    private Border ModuleOffCard()
    {
        var hint = Label(ui.Text("main.module_off_hint")); hint.TextWrapping = TextWrapping.Wrap; hint.Margin = new Thickness(0, 12, 0, 12);
        var card = Card(Row(hint, new Border())); card.Visibility = Visibility.Collapsed; return card;
    }

    /// A service's quota in one line: what is left in each window and a link to
    /// its trend on Quota, or the error with Retry.
    private Grid ProviderQuotaRow(string provider)
    {
        var end = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        var summary = Label("", 12.5); summary.TextTrimming = TextTrimming.CharacterEllipsis; summary.MaxWidth = 360;
        Identify(summary, "settings." + provider + ".quota", ""); end.Children.Add(summary);
        var trend = new Button { Content = ui.Text("main.quota.trend"), Style = (Style)FindResource("SettingsLink"), FontSize = 12.5, Margin = new Thickness(10, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center };
        Identify(trend, "settings." + provider + ".quota_trend", ui.Text("main.quota.trend"));
        trend.Click += async (_, _) => await OpenQuotaAsync(provider);
        end.Children.Add(trend);
        var retry = new Button { Content = ui.Text("connections.retry"), Margin = new Thickness(8, 0, 0, 0), Visibility = Visibility.Collapsed };
        Identify(retry, "settings." + provider + ".quota_retry", ui.Text("connections.retry"));
        retry.Click += async (_, _) => { await sourceReady; if (!sourceClosed && engine != null) await engine.SendAsync("retryQuota", new { provider }); };
        end.Children.Add(retry);
        quotaRows[provider] = (summary, trend, retry);
        return InfoRow(ui.Text("provider.usage"), end);
    }

    private readonly System.Collections.Generic.Dictionary<string, (Ellipse Dot, TextBlock State, TextBlock Detail, Button Action)> statusRows = new();

    /// A row of a module's Status card as the engine words it (`EngineStatusRow`):
    /// a dot and state, a line under it when the user has something to read, and
    /// at most one button. `key` is `<provider>.monitoring` or `<provider>.account`.
    private Grid ModuleStatusRow(string key, string title, string? info = null)
    {
        var action = new Button { Visibility = Visibility.Collapsed, VerticalAlignment = VerticalAlignment.Center };
        Identify(action, "settings." + key + ".action", ""); editors.Add(action);
        action.Click += async (sender, _) => { if (ReferenceEquals(sender, action) && action.IsEnabled && action.Tag is string kind) await RunStatusAction(key, kind); };
        var detail = Detail(""); detail.Visibility = Visibility.Collapsed; detail.TextWrapping = TextWrapping.Wrap;
        Identify(detail, "settings." + key + ".detail", ""); AutomationProperties.SetLiveSetting(detail, AutomationLiveSetting.Polite);
        var trailing = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        var dot = new Ellipse { Width = 7, Height = 7, Margin = new Thickness(0, 0, 7, 0), VerticalAlignment = VerticalAlignment.Center };
        dot.SetResourceReference(Shape.FillProperty, "SettingsSecondary");
        var state = Label(ui.Text("monitoring.checking"), 12.5); state.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary"); Identify(state, "settings." + key, state.Text);
        AutomationProperties.SetLiveSetting(state, AutomationLiveSetting.Polite);
        action.Margin = new Thickness(8, 0, 0, 0);
        trailing.Children.Add(dot); trailing.Children.Add(state); trailing.Children.Add(action);
        statusRows[key] = (dot, state, detail, action);
        return InfoRow(title, trailing, info, detail, "settings." + key);
    }

    /// Shows a Status row; `detail` replaces the engine's line when the page knows more.
    private void RefreshModuleStatusRow(string key, EngineStatusRow? row, string? detail = null)
    {
        if (!statusRows.TryGetValue(key, out var parts)) return;
        bool closed = providerConnectionClosed || engine?.IsConnectionClosed != false;
        if (closed) row = new EngineStatusRow("failed", "attention", ui.Text("windows.connection.closed"));
        SetStatus(parts.Dot, parts.State, row?.Text ?? ui.Text("monitoring.checking"), row?.Tone ?? "neutral");
        string line = detail ?? row?.Detail ?? "";
        parts.Detail.Text = line; AutomationProperties.SetName(parts.Detail, line);
        parts.Detail.Visibility = line.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        parts.Detail.SetResourceReference(TextBlock.ForegroundProperty, row?.Tone == "attention" ? "SettingsWarning" : "SettingsSecondary");
        string? label = row?.Action switch
        {
            "openCodex" => ui.Text("codex.hooks.open"), "retry" => ui.Text("connections.retry"), "rescan" => ui.Text("settings.rescan"), _ => null
        };
        parts.Action.Tag = closed ? null : row?.Action;
        parts.Action.Visibility = label == null || closed ? Visibility.Collapsed : Visibility.Visible;
        if (label != null)
        {
            parts.Action.Content = label; AutomationProperties.SetName(parts.Action, label);
            // The card's one prominent button is Task Monitoring's Open Codex.
            if (row?.Action == "openCodex" && key.EndsWith(".monitoring", StringComparison.Ordinal)) parts.Action.Style = (Style)FindResource("SettingsProminentButton");
            else parts.Action.ClearValue(StyleProperty);
        }
        parts.Action.IsEnabled = !closed && !busy && !session.RequiresRestart && !demo;
    }

    /// Runs the module's Settings action once the engine is ready.
    private async Task RunStatusAction(string key, string kind)
    {
        if (sourceClosed || engine == null || busy) return;
        string provider = key[..key.IndexOf('.')];
        try
        {
            await sourceReady;
            if (sourceClosed) return;
            switch (provider, kind)
            {
                case ("codex", "openCodex") when key == "codex.account": OpenCodexApplication(); break;
                case ("codex", "openCodex"): OpenCodexHooksGuide(); break;
                case ("codex", "retry"): await engine.SendAsync("retryCodexHooks"); break;
                case ("codex", "update"): await engine.SendAsync("updateCodexHooks"); break;
                case ("codex", "rescan"): sourceInspection = InspectSavedSourceAsync(); await engine.SendAsync("retryCodexHooks"); break;
                case ("claude", "retry"): await engine.SendAsync("retryClaudeSetup"); break;
                case (_, "rescan"): await engine.SendAsync("refreshLocalHarness", new { provider }); break;
            }
        }
        catch (Exception error) when (DeepSeekLoginWindow.Recoverable(error) || error is EngineCommandException) { if (!sourceClosed) ShowIssue("windows.connection.refresh_failed"); }
    }
    /// Codex Desktop itself, where the user signs in.
    private void OpenCodexApplication()
    {
        try { using var process = System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(GuideContent.CodexApplication) { UseShellExecute = true }); }
        catch (Exception error) when (error is System.ComponentModel.Win32Exception or InvalidOperationException) { ShowIssue("windows.pages.open_failed"); }
    }

    private void RefreshProviderQuotaRow(string provider)
    {
        if (!quotaRows.TryGetValue(provider, out var row)) return;
        var dashboard = engine?.LatestSnapshot?.QuotaDashboard?.Providers.FirstOrDefault(value => value.Provider == provider);
        bool closed = providerConnectionClosed || engine?.IsConnectionClosed != false;
        // While the Account row asks the user to sign in, the usage waits for it instead of repeating the read's error.
        var snapshot = engine?.LatestSnapshot;
        bool signIn = !closed && (provider == "codex" ? snapshot?.Modules?.FirstOrDefault(value => value.Provider == "codex")?.Account?.State == "signedOut"
            : provider == "claude" && snapshot?.ClaudeConnection?.State is "signedOut" or "workspaceNeeded");
        if (signIn)
        {
            row.Summary.Text = "—"; row.Summary.ToolTip = null; row.Summary.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary");
            row.Trend.Visibility = Visibility.Collapsed; row.Retry.Visibility = Visibility.Collapsed;
            AutomationProperties.SetName(row.Summary, row.Summary.Text); return;
        }
        string? error = closed ? ui.Text("windows.connection.closed") : dashboard?.Status is { State: "error" } status ? status.Message ?? ui.Text("provider.state.failed") : null;
        if (error != null)
        {
            row.Summary.Text = error; row.Summary.ToolTip = error; row.Summary.SetResourceReference(TextBlock.ForegroundProperty, "SettingsWarning");
            row.Trend.Visibility = Visibility.Collapsed; row.Retry.Visibility = Visibility.Visible;
            row.Retry.IsEnabled = !closed && !busy && !session.RequiresRestart && dashboard?.History?.Refreshing != true;
        }
        else
        {
            row.Summary.Text = dashboard?.UsageSummary is { Length: > 0 } summary ? summary : LegacyQuotaSummary(dashboard);
            row.Summary.ToolTip = null; row.Summary.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary");
            row.Trend.Visibility = Visibility.Visible; row.Retry.Visibility = Visibility.Collapsed;
        }
        AutomationProperties.SetName(row.Summary, row.Summary.Text);
    }

    // Older protocol 1 engines send the readings without a Settings summary.
    private string LegacyQuotaSummary(DashboardProvider? dashboard)
    {
        var parts = new List<string>();
        foreach (var (reading, key) in new[] { (dashboard?.FiveHour, "main.quota.left_5h"), (dashboard?.Weekly, "main.quota.left_7d") })
            if (reading?.RemainingPercent != null)
                parts.Add(ui.Text(key).Replace("%@", reading.ValueText, StringComparison.Ordinal).Replace("%%", "%", StringComparison.Ordinal));
        return parts.Count > 0 ? string.Join(" · ", parts) : dashboard?.FiveHour.FreshnessText is { Length: > 0 } fresh ? fresh : ui.Text("provider.state.searching");
    }

    /// Replaces the plain page title with a page's own header.
    private void SetPaneHeader(UIElement content)
    {
        if (headerColumn.Children.Count == 1 && headerColumn.Children[0] == content) return;
        headerColumn.Children.Clear();
        headerColumn.Children.Add(content);
    }
    /// Shows or hides an info button's explanation and paints the button to match.
    private void SetInfoShown(Button button, UIElement box, bool show) => SetInfoShown(ui, button, box, show);
    private static void SetInfoShown(UiText ui, Button button, UIElement box, bool show)
    {
        box.Visibility = show ? Visibility.Visible : Visibility.Collapsed;
        if (button.Content is IconGlyph glyph) glyph.SetResourceReference(IconGlyph.InkProperty, show ? "SettingsPrimary" : "SettingsSecondary");
        AutomationProperties.SetItemStatus(button, ui.Text(show ? "main.info_shown" : "main.info_hidden"));
    }
}
