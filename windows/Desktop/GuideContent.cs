using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace CodexPacer.Windows;

/// Page-local choices and samples never touch collection or the saved profile.
internal sealed partial class GuideContent : StackPanel
{
    private readonly UiText ui;
    private readonly PreferencesSession session;
    private readonly IStartupRegistration startup;
    private readonly NotificationSession? notifications;
    private readonly EngineClient? engine;
    private readonly Func<EngineSnapshot?> snapshot;
    private readonly GuideCatalog catalog;
    private readonly Action<string> settings;
    private readonly Action welcome;
    private readonly Func<Uri, bool>? launch;
    private readonly Action<string> copyLink;
    /// Starts an app or link outside Pacer; tests record the target instead.
    private readonly Func<string, bool>? start;
    private readonly List<Action> refresh = [];
    private readonly List<FrameworkElement> editors = [];
    private readonly TextBlock issue;
    private bool syncing, changing, showsMissingServices;
    private (string Provider, bool Found)[]? welcomeServices;
    internal event Action? WelcomeChanging;
    private Popup? code;
    private int copyRevision;
    private SupportShareSession? share;
    internal GuideContent(UiText ui, PreferencesSession session, IStartupRegistration startup, GuideCatalog catalog,
        Action<string> settings, Action welcome, EngineClient? engine = null, NotificationSession? notifications = null, Func<Uri, bool>? launch = null, Func<EngineSnapshot?>? snapshot = null, Action<string>? copyLink = null,
        Func<string, bool>? start = null)
    {
        this.ui = ui; this.session = session; this.startup = startup; this.catalog = catalog; this.start = start;
        this.settings = settings; this.welcome = welcome; this.engine = engine; this.notifications = notifications; this.launch = launch;
        this.snapshot = snapshot ?? (() => engine?.LatestSnapshot);
        this.copyLink = copyLink ?? Clipboard.SetText;
        issue = Text("", 11); Identify(issue, "guide.issue", ""); AutomationProperties.SetLiveSetting(issue, AutomationLiveSetting.Assertive);
        issue.SetResourceReference(TextBlock.ForegroundProperty, "SettingsWarning");
        issue.SetBinding(VisibilityProperty, new System.Windows.Data.Binding(nameof(TextBlock.Text)) { Source = issue, Converter = EmptyCollapses.Instance });
        Loaded += (_, _) => { session.Changed += PreferencesChanged; if (engine != null) engine.Snapshot += SnapshotChanged; if (notifications != null) notifications.Changed += Refresh; Refresh(); };
        Unloaded += (_, _) => { copyRevision++; session.Changed -= PreferencesChanged; if (engine != null) engine.Snapshot -= SnapshotChanged; if (notifications != null) notifications.Changed -= Refresh; if (code != null) code.IsOpen = false; share?.Dispose(); share = null; };
        PreviewKeyDown += (_, args) =>
        {
            if (args.Key != Key.Escape) return;
            if (code?.IsOpen == true) { code.IsOpen = false; args.Handled = true; }
            else if (qqCode?.IsOpen == true) { qqCode.IsOpen = false; args.Handled = true; }
        };
    }
    private void PreferencesChanged(DesktopPreferences value)
    {
        string next = value.AppTheme + "/" + value.AccentColor;
        if (next != look) { look = next; LookChanged?.Invoke(); }
        Refresh();
    }
    private void SnapshotChanged(EngineSnapshot _) => Dispatcher.InvokeAsync(Refresh);
    internal void Refresh()
    {
        if (!Dispatcher.CheckAccess()) { Dispatcher.InvokeAsync(Refresh); return; }
        if (welcomeServices != null && !welcomeServices.SequenceEqual(ServiceGroups()))
        {
            WelcomeChanging?.Invoke(); WelcomeStep(3); return;
        }
        syncing = true;
        try { foreach (var editor in editors) editor.IsEnabled = !changing && !session.RequiresRestart; foreach (var action in refresh) action(); }
        finally { syncing = false; }
    }
    private void Reset()
    {
        EndGuidePage(); welcomeServices = null;
        if (code != null) code.IsOpen = false;
        if (qqCode != null) qqCode.IsOpen = false; qqCode = null;
        share?.Dispose(); share = null;
        foreach (UIElement child in Children) if (child != issue) PageAccessibility.Retire(child);
        Children.Clear(); refresh.Clear(); editors.Clear(); Children.Add(issue); issue.Text = "";
    }
    internal DesktopPreferences Preferences => session.Current;
    internal event Action? LookChanged;
    private string look = "";
    internal static void Identify(DependencyObject value, string id, string name)
    { AutomationProperties.SetAutomationId(value, id); AutomationProperties.SetName(value, name); }
    private TextBlock Text(string text, double size = 13, bool bold = false)
    {
        var value = new TextBlock { Text = text, FontSize = size, FontWeight = bold ? FontWeights.SemiBold : FontWeights.Normal, TextWrapping = TextWrapping.Wrap, VerticalAlignment = VerticalAlignment.Center };
        value.SetResourceReference(TextBlock.ForegroundProperty, size < 12 ? "SettingsSecondary" : "SettingsPrimary"); return value;
    }
    /// Rows in one grouped box, separated by inset hairlines as on the Mac guide.
    private static Border Group(double inset, params UIElement[] rows)
    {
        var group = new Border { Child = GroupRows(rows), CornerRadius = new CornerRadius(12), BorderThickness = new Thickness(1) };
        group.SetResourceReference(Border.BackgroundProperty, "SettingsCard"); group.SetResourceReference(Border.BorderBrushProperty, "SettingsCardBorder"); return group;
    }
    private static StackPanel GroupRows(params UIElement[] rows)
    {
        var content = new StackPanel();
        for (int i = 0; i < rows.Length; i++)
        {
            if (i > 0)
            {
                var line = new Border { Height = 1, Margin = new Thickness(14, 0, 14, 0) }; line.SetResourceReference(Border.BackgroundProperty, "SettingsSeparator");
                var visible = new System.Windows.Data.MultiBinding { Converter = SeparatorVisibility.Instance };
                for (int j = 0; j <= i; j++) visible.Bindings.Add(new System.Windows.Data.Binding(nameof(Visibility)) { Source = rows[j] });
                line.SetBinding(VisibilityProperty, visible); content.Children.Add(line);
            }
            content.Children.Add(rows[i]);
        }
        return content;
    }
    /// An icon tile, a title over its detail, and an optional trailing control.
    private Grid TileRow(Border tile, string title, TextBlock detail, UIElement? control = null)
    {
        var row = new Grid { Margin = new Thickness(12, 10, 12, 10) };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto }); row.ColumnDefinitions.Add(new ColumnDefinition()); row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        tile.Margin = new Thickness(0, 0, 12, 0); row.Children.Add(tile);
        var labels = new StackPanel { VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 8, 0) };
        labels.Children.Add(Text(title)); detail.Margin = new Thickness(0, 2, 0, 0); labels.Children.Add(detail);
        Grid.SetColumn(labels, 1); row.Children.Add(labels);
        if (control != null) { Grid.SetColumn(control, 2); row.Children.Add(control); }
        return row;
    }
    private Button Button(string title, string id, Action action)
    {
        var button = new Button { Content = title, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 3, 0, 3) };
        Identify(button, id, title); button.Click += (_, _) => action(); return button;
    }
    private Button Link(string key, string action) => Button(ui.Text(key), "guide.link." + action, () =>
    { if (!GuideLinks.Open(catalog, action, launch)) issue.Text = ui.Text("windows.pages.open_failed"); });
    internal void OpenHelp() => settings("help");
    internal void OpenReleaseNotes() { if (!GuideLinks.Open(catalog, "releaseNotes", launch)) issue.Text = ui.Text("windows.pages.open_failed"); }
    private async Task Edit(Func<Task<bool>> change)
    {
        if (syncing || changing || session.RequiresRestart) return;
        WelcomeChanging?.Invoke(); changing = true; issue.Text = ""; Refresh();
        try { if (!await change()) issue.Text = ui.Text("windows.settings.save_failed"); }
        catch (Exception error) when (error is IOException or OperationCanceledException or EngineCommandException) { issue.Text = ui.Text("windows.settings.apply_failed"); }
        finally { changing = false; if (IsLoaded) Refresh(); }
    }
    private CheckBox Switch(string title, string id, Func<bool> read, Func<bool, Task<bool>> write)
    {
        var check = new CheckBox { Style = (Style)FindResource("SettingsSwitch"), VerticalAlignment = VerticalAlignment.Center };
        Identify(check, id, title); editors.Add(check); refresh.Add(() => check.IsChecked = read());
        RoutedEventHandler changed = async (_, _) => { if (!syncing) { bool value = check.IsChecked == true; await Edit(() => write(value)); } };
        check.Checked += changed; check.Unchecked += changed; return check;
    }
    private async Task<bool> Preference(Func<DesktopPreferences, DesktopPreferences> edit) => await session.ChangeAsync(edit) == PreferencesApplyResult.Applied;
    private CheckBox Login(string title, string id)
    {
        var check = Switch(title, id, () => startup.Read().Registered, value => Task.FromResult(startup.Set(value)));
        refresh.Add(() => check.IsEnabled = !changing && !session.RequiresRestart && startup.Read().Available); return check;
    }
    internal static readonly string[] WelcomePages = ["main.welcome.title", "welcome.task.title", "welcome.placement.title", "main.welcome.services_title", "main.welcome.finish_title"];

    internal void WelcomeStep(int step)
    {
        Reset();
        Width = step switch { 0 or 1 => 640, 4 => 600, _ => double.NaN };
        var title = Text(ui.Text(WelcomePages[step]), 26, true);
        title.FontWeight = FontWeights.Bold;
        title.Margin = new Thickness(0, 0, 0, 7);
        AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level1);
        var heading = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Center,
            Margin = step is 0 or 2 ? new Thickness(0, 26, 0, 14) : new Thickness(0, 34, 0, 18) };
        if (step == 0) heading.Children.Add(new DecorativeImage { Width = 40, Height = 40, Margin = new Thickness(0, 0, 12, 0),
            Source = BitmapFrame.Create(new Uri(Path.Combine(AppContext.BaseDirectory, "Assets/Pacer.ico"))) });
        heading.Children.Add(title); Children.Add(heading);
        switch (step)
        {
            case 0:
                if (catalog.Samples is { } overview) WelcomeOverview(overview);
                break;
            case 1:
                if (catalog.Samples is { } samples) TaskRowGuide(samples, this, help: false);
                break;
            case 2:
                Children.Add(SettingsWindow.ModeCards(14, new Thickness(0),
                    ModeCard("notch", ui.Text("settings.notch"), ui.Text("welcome.placement.island_detail"), GuideArt.Placement(true)),
                    ModeCard("free", ui.Text("appearance.free_move"), ui.Text("welcome.placement.free_detail"), GuideArt.Placement(false, catalog.Samples?.Badge)),
                    ModeCard("taskbar", ui.Text("windows.taskbar"), ui.Text("windows.taskbar_detail"), GuideArt.TaskbarScene())));
                Children.Add(PlacementOptions());
                break;
            case 3:
                welcomeServices = ServiceGroups();
                Children.Add(ModuleCards(welcomeServices.Where(item => item.Found).Select(item => item.Provider).ToArray()));
                string[] folded = welcomeServices.Where(item => !item.Found).Select(item => item.Provider).ToArray();
                if (folded.Length > 0)
                {
                    var more = new Expander { IsExpanded = showsMissingServices, Margin = new Thickness(0, 14, 0, 0) };
                    more.SetResourceReference(StyleProperty, "SettingsDisclosure");
                    var inner = ModuleCards(folded); inner.Margin = new Thickness(0, 10, 0, 0); more.Content = inner;
                    void Disclosure()
                    {
                        showsMissingServices = more.IsExpanded;
                        string label = showsMissingServices ? ui.Text("welcome.modules.less") : ui.Text("welcome.modules.more")
                            .Replace("%ld", folded.Length.ToString(System.Globalization.CultureInfo.CurrentCulture), StringComparison.Ordinal);
                        more.Header = label; Identify(more, "welcome.modules.more", label);
                    }
                    more.Expanded += (_, _) => { WelcomeChanging?.Invoke(); Disclosure(); };
                    more.Collapsed += (_, _) => { WelcomeChanging?.Invoke(); Disclosure(); };
                    Disclosure(); Children.Add(more);
                }
                break;
            default:
                // One switch for every service's ring; Settings keeps one per service.
                string[] localRings = (snapshot()?.Modules ?? []).Where(value => value.Local == true && value.HasTaskProgress == true).Select(value => value.Provider).ToArray();
                var rings = Switch(ui.Text("main.claude.ring"), "welcome.rings", () => session.Current.ClaudeProgressRing || session.Current.CodexProgressRing || session.Current.DeepSeekProgressRing
                        || localRings.Any(provider => !session.Current.DisabledHarnessProgress.Contains(provider)),
                    value => Preference(p => p with { ClaudeProgressRing = value, CodexProgressRing = value, DeepSeekProgressRing = value,
                        DisabledHarnessProgress = value ? p.DisabledHarnessProgress.Except(localRings).ToArray() : p.DisabledHarnessProgress.Union(localRings).ToArray() }));
                var notification = Switch(ui.Text("settings.system_notifications"), "welcome.notifications", () => notifications?.DesiredEnabled == true,
                    async value => notifications != null && await notifications.SetEnabledAsync(value) == NotificationChangeResult.Applied);
                refresh.Add(() => notification.IsEnabled = !changing && !session.RequiresRestart && notifications != null);
                var notificationProblem = Text("", 11.5); notificationProblem.SetResourceReference(TextBlock.ForegroundProperty, "SettingsWarning");
                refresh.Add(() =>
                {
                    bool denied = notifications?.Availability == NotificationAvailability.Denied;
                    notificationProblem.Text = denied ? ui.Text("windows.settings.notification_denied") : "";
                    notificationProblem.Visibility = denied ? Visibility.Visible : Visibility.Collapsed;
                });
                var loginProblem = Text("", 11.5); Identify(loginProblem, "welcome.system.status", ""); loginProblem.SetResourceReference(TextBlock.ForegroundProperty, "SettingsWarning");
                refresh.Add(() =>
                {
                    string blocked = StartupDetail();
                    loginProblem.Text = blocked; AutomationProperties.SetName(loginProblem, blocked);
                    loginProblem.Visibility = blocked.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
                });
                var layout = Button(ui.Text("welcome.go"), "welcome.collapsed", () => settings("collapsedBar"));
                var ringRow = ChoiceRow(GuideArt.Tile("circle.circle", Color.FromRgb(48, 176, 199), 28), ui.Text("main.claude.ring"), ui.Text("main.welcome.ring_info"), null, rings);
                ringRow.Children.Add(TrustNote());
                var choices = Group(54,
                    ringRow,
                    ChoiceRow(GuideArt.Tile("bell.badge", Color.FromRgb(255, 77, 74), 28), ui.Text("settings.system_notifications"), ui.Text("main.welcome.notifications_info"), notificationProblem, notification),
                    ChoiceRow(GuideArt.Tile("power", Color.FromRgb(51, 189, 102), 28), ui.Text("settings.open_at_login"), ui.Text("main.welcome.login_info"), loginProblem, Login(ui.Text("settings.open_at_login"), "welcome.startup")),
                    ChoiceRow(GuideArt.Tile("rectangle.split.1x2", Color.FromRgb(51, 56, 69), 28), ui.Text("welcome.layout.title"), ui.Text("main.welcome.layout_info"), null, layout));
                // With Codex on, its two steps come first: without them no Codex task shows.
                var codex = CodexSetup(welcome: true); Children.Add(codex);
                Children.Add(choices);
                break;
        }
        Refresh();
    }
    private (string Provider, bool Found)[] ServiceGroups()
    {
        var modules = snapshot()?.Modules;
        if (modules == null || modules.Count == 0) return DesktopPreferences.LegacyProviders.Select(id => (id, true)).ToArray();
        return modules.Where(module => DesktopPreferences.ValidProviderId(module.Provider))
            .Select(module => (module.Provider, module.Installed != false)).ToArray();
    }

    private Border PlacementOptions()
    {
        var controls = new CollapseExpandControls(ui, "welcome.placement", editors, () => !syncing && !changing && !session.RequiresRestart,
            change => Edit(() => Preference(change)));
        // The two island rows (including Free Move's extra line) and the two taskbar hints
        // share the space above the alert switches. An expanded info box can still grow.
        var options = new Grid { MinHeight = 104 };
        var island = GroupRows(controls.Rows);
        island.VerticalAlignment = VerticalAlignment.Center;
        options.Children.Add(island);
        var taskbar = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        var layout = Text(ui.Text("windows.welcome.taskbar_layout"), 12);
        layout.Margin = new Thickness(14, 6, 14, 6);
        Identify(layout, "welcome.placement.taskbar_layout", layout.Text);
        var promotion = new TaskbarPromotionHint(ui, "welcome.placement") { Margin = new Thickness(14, 0, 14, 6) };
        taskbar.Children.Add(layout); taskbar.Children.Add(promotion); options.Children.Add(taskbar);
        refresh.Add(() =>
        {
            var value = session.Current;
            controls.Refresh(value);
            taskbar.Visibility = value.TaskbarMode ? Visibility.Visible : Visibility.Collapsed;
            promotion.Refresh(value);
        });
        const string popupId = "welcome.placement.popups", soundId = "welcome.placement.alertSound";
        string popupTitle = ui.Text("show_expand.popups"), soundTitle = ui.Text("main.notify.alert_sound");
        var popups = Switch(popupTitle, popupId, () => session.Current.IslandAlertPopups,
            on => Preference(p => p with { IslandAlertPopups = on }));
        var sound = Switch(soundTitle, soundId, () => session.Current.TaskAlertSound,
            on => Preference(p => p with { TaskAlertSound = on }));
        var group = Group(0, options,
            SettingsWindow.InfoRow(ui, popupTitle, popups, ui.Text("show_expand.popups_info"), id: popupId),
            SettingsWindow.InfoRow(ui, soundTitle, sound, ui.Text("main.notify.alert_sound_info"), id: soundId));
        group.Margin = new Thickness(0, 14, 0, 0);
        return group;
    }
    private RadioButton ModeCard(string mode, string title, string detail, FrameworkElement art)
    {
        var card = new RadioButton { Style = (Style)FindResource("SettingsArtChoice"), GroupName = "welcome.mode", Height = double.NaN, HorizontalContentAlignment = HorizontalAlignment.Stretch };
        var content = new StackPanel { Margin = new Thickness(2, 2, 2, 4) };
        content.Children.Add(art);
        var heading = new DockPanel { Margin = new Thickness(0, 12, 0, 0) };
        var mark = new IconGlyph { Width = 17, Height = 17, VerticalAlignment = VerticalAlignment.Center }; DockPanel.SetDock(mark, Dock.Right); heading.Children.Add(mark);
        heading.Children.Add(Text(title, 14, true)); content.Children.Add(heading);
        var text = Text(detail, 11.5); text.Margin = new Thickness(0, 3, 0, 0); text.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary"); content.Children.Add(text);
        card.Content = content; Identify(card, "welcome.mode." + mode, title);
        bool Selected(DesktopPreferences p) => mode == "taskbar" ? p.TaskbarMode
            : !p.TaskbarMode && (p.DisplayMode == "notch") == (mode == "notch");
        refresh.Add(() =>
        {
            bool selected = Selected(session.Current);
            card.IsChecked = selected;
            mark.Symbol = selected ? "checkmark.circle" : "empty.circle";
            mark.SetResourceReference(IconGlyph.InkProperty, selected ? "SettingsAccent" : "SettingsSecondary");
        });
        editors.Add(card);
        card.Checked += async (_, _) =>
        {
            if (!syncing && !Selected(session.Current)) await Edit(() => Preference(p => mode == "taskbar"
                ? GuideControls.UseTaskbar(p) : p with { TaskbarMode = false, DisplayMode = mode == "notch" ? "notch" : "floating" }));
        };
        return card;
    }
    /// A row of the last page: a tile, the title with an info button, then its control.
    /// A problem shows under the title in amber; the explanation opens under the row.
    private StackPanel ChoiceRow(Border tile, string title, string info, TextBlock? problem, UIElement control)
    {
        var row = new Grid { Margin = new Thickness(12, 10, 12, 10) };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto }); row.ColumnDefinitions.Add(new ColumnDefinition()); row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        tile.Margin = new Thickness(0, 0, 12, 0); row.Children.Add(tile);
        var labels = new StackPanel { VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 8, 0) };
        var heading = new StackPanel { Orientation = Orientation.Horizontal }; heading.Children.Add(Text(title));
        var box = new Border { CornerRadius = new CornerRadius(8), Padding = new Thickness(11, 9, 11, 9), Margin = new Thickness(52, 0, 12, 10), Visibility = Visibility.Collapsed };
        box.SetResourceReference(Border.BackgroundProperty, "SettingsInfoFill");
        var body = Text(info, 12); body.LineHeight = 17; body.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary"); box.Child = body;
        var glyph = new IconGlyph { Symbol = "info.circle", Width = 14, Height = 14 }; glyph.SetResourceReference(IconGlyph.InkProperty, "SettingsSecondary");
        var button = new Button { Style = (Style)FindResource("SettingsSidebarButton"), Width = 22, Height = 22, Padding = new Thickness(0), Margin = new Thickness(3, -2, 0, -2), Content = glyph, VerticalAlignment = VerticalAlignment.Center };
        Identify(button, "welcome.info." + (AutomationProperties.GetAutomationId(control) is { Length: > 0 } id ? id : title), ui.Text("main.info").Replace("%@", title, StringComparison.Ordinal));
        button.Click += (_, _) =>
        {
            WelcomeChanging?.Invoke();
            bool show = box.Visibility != Visibility.Visible; box.Visibility = show ? Visibility.Visible : Visibility.Collapsed;
            glyph.SetResourceReference(IconGlyph.InkProperty, show ? "SettingsPrimary" : "SettingsSecondary");
            AutomationProperties.SetItemStatus(button, ui.Text(show ? "main.info_shown" : "main.info_hidden"));
        };
        AutomationProperties.SetItemStatus(button, ui.Text("main.info_hidden"));
        heading.Children.Add(button); labels.Children.Add(heading);
        if (problem != null) { problem.Margin = new Thickness(0, 2, 0, 0); labels.Children.Add(problem); }
        Grid.SetColumn(labels, 1); row.Children.Add(labels);
        if (control is FrameworkElement end) end.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(control, 2); row.Children.Add(control);
        AutomationProperties.SetHelpText(control, info);
        var host = new StackPanel(); host.Children.Add(row); host.Children.Add(box); return host;
    }
    /// Under the ring switch: the apps that must still trust Pacer's progress
    /// tool themselves, with a way to their page in Settings.
    private Border TrustNote()
    {
        var note = new Border { CornerRadius = new CornerRadius(8), Padding = new Thickness(11, 7, 8, 7), Margin = new Thickness(52, 0, 12, 10), Visibility = Visibility.Collapsed };
        note.SetResourceReference(Border.BackgroundProperty, "SettingsNoticeFill");
        var grid = new Grid(); grid.ColumnDefinitions.Add(new ColumnDefinition()); grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var text = Text("", 12); text.SetResourceReference(TextBlock.ForegroundProperty, "SettingsNoticeText");
        text.VerticalAlignment = VerticalAlignment.Center; text.Margin = new Thickness(0, 0, 10, 0); grid.Children.Add(text);
        string? first = null;
        var open = Button(ui.Text("progress_guide.onboarding.action"), "welcome.rings.trust", () => { if (first != null) settings(first); });
        Grid.SetColumn(open, 1); grid.Children.Add(open);
        note.Child = grid; Identify(note, "welcome.rings.note", "");
        refresh.Add(() =>
        {
            var waiting = (snapshot()?.Modules ?? []).Where(module => module.Enabled && module.ProgressConnector == true
                && !session.Current.DisabledHarnessProgress.Contains(module.Provider, StringComparer.Ordinal)
                && module.ProgressGuide is { } guide && (guide.Attention || guide.Stage == "adding")).ToArray();
            first = waiting.FirstOrDefault()?.Provider;
            string names = string.Join(ui.Text("progress_guide.onboarding.separator"), waiting.Select(module => module.DisplayName ?? module.Provider));
            text.Text = waiting.Length == 0 ? "" : ui.Text(waiting.Length == 1 ? "progress_guide.onboarding.one" : "progress_guide.onboarding.many").Replace("%@", names, StringComparison.Ordinal);
            AutomationProperties.SetName(note, text.Text);
            note.Visibility = waiting.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        });
        return note;
    }
    private string StartupDetail()
    {
        var state = startup.Read();
        return state.BlockReason switch { StartupBlockReason.Disabled => ui.Text("windows.settings.startup_disabled"), StartupBlockReason.Policy => ui.Text("windows.settings.startup_policy"),
            StartupBlockReason.OtherInstallation => ui.Text("windows.settings.startup_other"), StartupBlockReason.Unknown => ui.Text("windows.settings.startup_unknown"), _ => "" };
    }
    /// Up to three cards a row, the same width as before.
    private Grid ModuleCards(string[] providers)
    {
        var grid = new Grid();
        const int columns = 3;
        for (int column = 0; column < columns; column++)
        {
            if (column > 0) grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(12) });
            grid.ColumnDefinitions.Add(new ColumnDefinition());
        }
        for (int i = 0; i < providers.Length; i++)
        {
            if (i % columns == 0) { if (i > 0) grid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(12) }); grid.RowDefinitions.Add(new RowDefinition()); }
            var card = Module(providers[i]); Grid.SetColumn(card, i % columns * 2); Grid.SetRow(card, i / columns * 2); grid.Children.Add(card);
        }
        return grid;
    }
    private Border Module(string provider)
    {
        // Onboarding names a module as Settings does, with the edition, as on the Mac.
        string name = provider switch
        {
            "codex" => "Codex", "claude" => "Claude", "deepseek" => "DeepSeek",
            _ when ui.Has("module." + provider + ".title") => ui.Text("module." + provider + ".title"),
            _ => snapshot()?.Modules?.FirstOrDefault(value => value.Provider == provider)?.DisplayName ?? provider
        };
        var layout = new Grid { Margin = new Thickness(16) };
        foreach (var height in new[] { GridLength.Auto, GridLength.Auto, new GridLength(1, GridUnitType.Star), GridLength.Auto }) layout.RowDefinitions.Add(new RowDefinition { Height = height });
        var top = new Grid();
        var tile = ProviderIcon.Tile(provider, 40); tile.HorizontalAlignment = HorizontalAlignment.Left; top.Children.Add(tile);
        var toggle = Switch(name, "welcome.module." + provider, () => session.Current.ProviderModes.GetValueOrDefault(provider, "automatic") switch
        { "enabled" => true, "disabled" => false, _ => snapshot()?.Modules?.FirstOrDefault(value => value.Provider == provider)?.Enabled == true },
            value => Preference(p => p with { ProviderModes = new(p.ProviderModes) { [provider] = value ? "enabled" : "disabled" } }));
        toggle.HorizontalAlignment = HorizontalAlignment.Right; toggle.VerticalAlignment = VerticalAlignment.Top; top.Children.Add(toggle); layout.Children.Add(top);
        var title = Text(name, 15, true); title.Margin = new Thickness(0, 9, 0, 0); Grid.SetRow(title, 1); layout.Children.Add(title);
        var statusLine = new Grid { Margin = new Thickness(0, 3, 0, 8), VerticalAlignment = VerticalAlignment.Top };
        statusLine.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto }); statusLine.ColumnDefinitions.Add(new ColumnDefinition());
        var ready = new IconGlyph { Symbol = "checkmark.circle", Width = 13, Height = 13, Margin = new Thickness(0, 1, 5, 0), VerticalAlignment = VerticalAlignment.Top };
        ready.SetResourceReference(IconGlyph.InkProperty, "SettingsSuccess"); statusLine.Children.Add(ready);
        var status = Text("", 11); status.MaxHeight = 32; status.TextTrimming = TextTrimming.CharacterEllipsis; status.VerticalAlignment = VerticalAlignment.Top;
        Identify(status, "welcome.module." + provider + ".status", name); Grid.SetColumn(status, 1); statusLine.Children.Add(status);
        Grid.SetRow(statusLine, 2); layout.Children.Add(statusLine);
        Uri? getWebsite = null;
        var action = Button(ui.Text("welcome.module.settings"), "welcome.module." + provider + ".action", () =>
        {
            if (getWebsite == null) settings(provider);
            else if (!SettingsPagePolicy.OpenWebsite(getWebsite, launch)) issue.Text = ui.Text("windows.pages.open_failed");
        });
        action.HorizontalAlignment = HorizontalAlignment.Left; action.FontSize = 12; action.Padding = new Thickness(9, 2, 9, 2); action.Margin = new Thickness(0);
        Grid.SetRow(action, 3); layout.Children.Add(action);
        refresh.Add(() =>
        {
            var latest = snapshot(); var module = latest?.Modules?.FirstOrDefault(value => value.Provider == provider);
            bool enabled = toggle.IsChecked == true, isReady = false, connects = false; string? titleKey = null;
            string text = catalog.ModuleOff.TryGetValue(provider, out var off) ? off : name;
            if (module?.Installed == false)
            {
                string missing = "welcome.module." + provider + "_missing";
                text = ui.Has(missing) ? ui.Text(missing) : name; titleKey = "welcome.module.settings";
            }
            else if (enabled)
            {
                if (module?.Installed == null) text = ui.Text("claude.account.checking");
                else if (provider == "claude" && latest?.ClaudeConnection?.State == "checking" || provider == "deepseek" && latest?.DeepseekConnection?.Refreshing == true && latest.Wallet?.Balance == null)
                    text = ui.Text("claude.account.checking");
                else if (provider == "claude" && latest?.ClaudeConnection is { State: not "signedIn" } claude)
                { text = ui.Text(claude.State == "workspaceNeeded" ? "claude.account.workspace_needed" : "welcome.module.sign_in_detail"); titleKey = claude.State == "workspaceNeeded" ? "claude.quota.choose_workspace" : "welcome.module.sign_in"; connects = true; }
                else if (module?.ReportsAccountCredits == true && latest?.Demo != true && latest?.AccountCredits?.Any(value => value.Provider == provider) != true)
                { text = ui.Text("welcome.module.credits_sign_in_detail"); titleKey = "welcome.module.sign_in"; connects = true; }
                else if (provider == "deepseek" && latest?.Wallet?.Balance == null)
                { bool key = latest?.DeepseekConnection?.Mode == "apiKey"; text = ui.Text(key ? "welcome.module.balance_detail" : "welcome.module.balance_sign_in_detail"); titleKey = key ? "deepseek.paste_key_short" : "welcome.module.sign_in"; connects = true; }
                else { text = ui.Text("welcome.module.ready") + (session.Current.ProviderModes.GetValueOrDefault(provider, "automatic") == "automatic" ? " · " + ui.Text("welcome.module.automatic") : ""); isReady = true; }
            }
            status.Text = text; status.ToolTip = text; AutomationProperties.SetName(status, text); ready.Visibility = isReady ? Visibility.Visible : Visibility.Collapsed;
            title.SetResourceReference(TextBlock.ForegroundProperty, enabled ? "SettingsPrimary" : "SettingsSecondary"); tile.Opacity = enabled ? 1 : 0.45;
            getWebsite = module is { Local: true, HasApplication: false } && Uri.TryCreate(module.Website, UriKind.Absolute, out var site) &&
                site.Scheme == Uri.UriSchemeHttps ? site : null;
            string? actionText = getWebsite != null ? HarnessAccountCard.Fields(ui, "modules.get", name) : titleKey == null ? null : ui.Text(titleKey);
            action.Visibility = actionText == null ? Visibility.Collapsed : Visibility.Visible;
            if (actionText != null) { action.Content = actionText; AutomationProperties.SetName(action, actionText); }
            // Connecting is what the card waits for, so it takes the provider's color.
            if (connects) { action.Background = new SolidColorBrush(GuideArt.ProviderTile(provider)); action.Foreground = new SolidColorBrush(Color.FromArgb(222, 0, 0, 0)); }
            else { action.ClearValue(Control.BackgroundProperty); action.ClearValue(Control.ForegroundProperty); }
        });
        var card = new Border { Child = layout, CornerRadius = new CornerRadius(14), MinHeight = 168, BorderThickness = new Thickness(1) };
        card.SetResourceReference(Border.BackgroundProperty, "SettingsCard"); card.SetResourceReference(Border.BorderBrushProperty, "SettingsCardBorder"); return card;
    }
    /// A highlight's symbol in the accent color on a soft tile of the same hue, as on the Mac.
    private static Border FeatureSymbol(string symbol, double size)
    {
        var glyph = new IconGlyph { Symbol = GuideArt.Symbol(symbol), Width = size * 0.52, Height = size * 0.52 };
        glyph.SetResourceReference(IconGlyph.InkProperty, "SettingsAccent");
        var tile = new Border { Width = size, Height = size, CornerRadius = new CornerRadius(size * 0.26), Child = glyph };
        tile.SetResourceReference(Border.BackgroundProperty, "SettingsAccentSoft"); return tile;
    }
    /// The update note draws each highlight larger, as a feature list without cards.
    internal void Releases(IEnumerable<GuideRelease> releases, bool large = false)
    {
        Reset(); var list = releases.ToList();
        foreach (var release in list)
        {
            // Skipped updates keep their own headings, newest first.
            if (list.Count > 1)
            {
                var heading = Text(release.Title, 12); heading.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary");
                heading.Margin = new Thickness(large ? 0 : 10, release == list[0] ? 0 : large ? 22 : 14, 0, large ? 16 : 6); if (large) heading.FontWeight = FontWeights.SemiBold; Children.Add(heading);
            }
            var rows = new List<UIElement>();
            foreach (var item in release.Items)
            {
                // The update note keeps each explanation behind ⓘ, as Help & Updates does.
                if (large && item.Control == "codexHooksSetup") { Children.Add(CodexSetup()); continue; }
                if (large) { var feature = InfoFeatureRow(item, true, updateNote: true); feature.Margin = new Thickness(0, 0, 0, 14); Children.Add(feature); continue; }
                UIElement? control = item.Control switch
                {
                    "openAtLogin" => Login(item.Title, "guide.control.openAtLogin"),
                    "showAppButtons" => Switch(item.Title, "guide.control.showAppButtons", () => session.Current.ShowAppButtons, value => Preference(p => p with { ShowAppButtons = value })),
                    "showEmbeddedSessions" => EmbeddedControl(item.Title, item.Detail),
                    _ => PaneLink(item)
                };
                string detail = item.Control == "openAtLogin" ? ui.Text("windows.settings.open_at_login_detail") : item.Detail;
                rows.Add(TileRow(FeatureSymbol(item.Symbol, 28), item.Title, Text(detail, 11.5), control));
            }
            if (!large) Children.Add(Group(50, rows.ToArray()));
        }
        Refresh();
    }
    /// Help & Updates' What's New, as on the Mac: the newest note as a feature
    /// list with the release notes one click away, then every earlier version
    /// folded to one line of its highlights. Explanations wait behind info buttons.
    internal void SettingsReleases(IEnumerable<GuideRelease> history)
    {
        Reset(); var list = history.ToList();
        if (list.Count == 0) { Refresh(); return; }
        var latest = new StackPanel();
        var header = new DockPanel { Margin = new Thickness(0, 0, 0, 16) };
        var notes = new Button { Content = ui.Text("whats_new.release_notes") + " ↗", Style = (Style)FindResource("SettingsLink"), FontSize = 12.5, VerticalAlignment = VerticalAlignment.Center };
        Identify(notes, "guide.releaseNotes", ui.Text("whats_new.release_notes")); notes.Click += (_, _) => OpenReleaseNotes();
        DockPanel.SetDock(notes, Dock.Right); header.Children.Add(notes);
        var title = Text(VersionTitle(list[0]), 15, true); AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level2); header.Children.Add(title);
        latest.Children.Add(header);
        foreach (var item in list[0].Items) { var row = InfoFeatureRow(item, true); row.Margin = new Thickness(0, latest.Children.Count > 1 ? 16 : 0, 0, 0); latest.Children.Add(row); }
        Children.Add(Card(latest, new Thickness(18)));
        if (list.Count > 1)
        {
            var heading = Text(ui.Text("whats_new.earlier"), 12, true); heading.Margin = new Thickness(4, 0, 0, 8); heading.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary");
            Children.Add(heading);
            var earlier = new StackPanel();
            foreach (var release in list.Skip(1))
            {
                var rows = new StackPanel { Margin = new Thickness(34, 0, 14, 12) };
                foreach (var item in release.Items) { var row = InfoFeatureRow(item, false); row.Margin = new Thickness(0, rows.Children.Count > 0 ? 12 : 0, 0, 0); rows.Children.Add(row); }
                var fold = new Expander { Header = release.Version, Tag = string.Join(" · ", release.Items.Select(item => item.Title)), Content = rows, Style = (Style)FindResource("SettingsReleaseFold") };
                Identify(fold, "whats_new.release." + release.Version, VersionTitle(release));
                if (earlier.Children.Count > 0) { var line = new Border { Height = 1, Margin = new Thickness(14, 0, 14, 0) }; line.SetResourceReference(Border.BackgroundProperty, "SettingsSeparator"); earlier.Children.Add(line); }
                earlier.Children.Add(fold);
            }
            Children.Add(Card(earlier, new Thickness(0)));
        }
        Refresh();
    }
    /// Whether the update note's Codex steps are done, after each change of the hooks' state.
    internal event Action<bool>? CodexSetupChanged;
    /// The two steps for the hooks' state, as Settings → Remote reads it: updating Codex
    /// (`checking`, `needed`, `ready`) and allowing Pacer in Codex (`waiting`, `open`,
    /// `manual` without Codex Desktop, `done`, `failed`).
    internal static (string Update, string Allow) CodexSetupSteps(CodexHooks? hooks) => hooks?.State switch
    {
        "needsCodexUpdate" => ("needed", "waiting"),
        "needsApproval" => ("ready", hooks.OpensSettings == true ? "open" : "manual"),
        "running" => ("ready", "done"),
        "installFailed" => ("ready", "failed"),
        _ => ("checking", "waiting")
    };
    private sealed record SetupStep(string Digit, StackPanel Host, Border Badge, TextBlock Number, IconGlyph Mark, TextBlock Detail, Button Action, Button? Info, Border? Hint);
    /// The Codex reason and its two steps, which follow the hooks' live state: update
    /// Codex, then allow Pacer in Codex with the floating guide beside it. The update
    /// note puts the reason above the steps; the welcome guide's last page titles the
    /// card and shows it only while the Codex module is on.
    private StackPanel CodexSetup(bool welcome = false)
    {
        var host = new StackPanel();
        var reason = Text(ui.Text(welcome ? "welcome.codex_setup.reason" : "whats_new.codex_setup.reason"), welcome ? 11.5 : 12.5); reason.LineHeight = welcome ? 16 : 18;
        reason.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary");
        Identify(reason, "guide.codexSetup.reason", reason.Text);
        var update = Step("update", "1", ui.Text("whats_new.codex_setup.update"), ui.Text("whats_new.codex_setup.update_hint_windows"), welcome);
        var allow = Step("allow", "2", ui.Text("whats_new.codex_setup.allow"), null, welcome);
        string allowState = ""; bool desktop = false;
        update.Action.Click += (_, _) => Start(desktop ? CodexApplication : CodexPage);
        allow.Action.Click += (_, _) => { if (allowState == "failed") _ = RetryCodexHooks(); else OpenCodexSettings(); };
        var rows = new StackPanel();
        if (welcome)
        {
            var title = Text(ui.Text("welcome.codex_setup.title"), 13, true); title.Margin = new Thickness(14, 6, 14, 2);
            AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level2); rows.Children.Add(title);
            reason.Margin = new Thickness(14, 0, 14, 6); rows.Children.Add(reason);
            var top = new Border { Height = 1 }; top.SetResourceReference(Border.BackgroundProperty, "SettingsSeparator"); rows.Children.Add(top);
        }
        else { reason.TextAlignment = TextAlignment.Center; reason.Margin = new Thickness(0, 0, 0, 16); host.Children.Add(reason); }
        rows.Children.Add(update.Host);
        var line = new Border { Height = 1, Margin = new Thickness(50, 0, 0, 0) }; line.SetResourceReference(Border.BackgroundProperty, "SettingsSeparator"); rows.Children.Add(line);
        rows.Children.Add(allow.Host);
        var card = Card(rows, new Thickness(0)); card.Margin = new Thickness(0, 0, 0, welcome ? 12 : 18); host.Children.Add(card);
        if (welcome) Identify(host, "welcome.codexSetup", ui.Text("welcome.codex_setup.title"));
        refresh.Add(() =>
        {
            if (welcome) host.Visibility = (snapshot()?.Modules ?? []).Any(module => module.Provider == "codex" && module.Enabled) ? Visibility.Visible : Visibility.Collapsed;
            var hooks = snapshot()?.CodexHooks;
            var (updateState, next) = CodexSetupSteps(hooks); allowState = next; desktop = hooks?.OpensSettings == true;
            Show(update, updateState switch { "ready" => "done", "needed" => "attention", _ => "checking" },
                ui.Text(updateState switch { "ready" => "whats_new.codex_setup.update_ready", "needed" => "whats_new.codex_setup.update_needed", _ => "whats_new.codex_setup.checking" }),
                updateState == "needed" ? ui.Text("whats_new.codex_setup.update_action") : null, true);
            // How to check in the Store applies to Codex Desktop only.
            bool hint = updateState == "needed" && desktop;
            if (update.Info != null) update.Info.Visibility = hint ? Visibility.Visible : Visibility.Collapsed;
            if (update.Hint != null && !hint) update.Hint.Visibility = Visibility.Collapsed;
            Show(allow, next switch { "done" => "done", "failed" => "attention", "open" or "manual" => "active", _ => "number" },
                ui.Text(next switch
                {
                    "done" => "whats_new.codex_setup.done", "failed" => "whats_new.codex_setup.failed", "manual" => "whats_new.codex_setup.allow_manual",
                    "waiting" when updateState == "needed" => "whats_new.codex_setup.allow_waiting", _ => "whats_new.codex_setup.allow_detail"
                }),
                next switch { "open" => ui.Text("codex.hooks.open"), "failed" => ui.Text("connections.retry"), _ => null }, next == "open");
            CodexSetupChanged?.Invoke(next == "done");
        });
        return host;
    }
    private SetupStep Step(string id, string number, string title, string? hint, bool compact)
    {
        var host = new StackPanel { Margin = new Thickness(14, compact ? 2 : 12, 14, compact ? 2 : 12) };
        var row = new Grid();
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto }); row.ColumnDefinitions.Add(new ColumnDefinition()); row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var badge = new Border { Width = 24, Height = 24, CornerRadius = new CornerRadius(12), VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, 1, 12, 0) };
        var digits = new TextBlock { Text = number, FontSize = 12, FontWeight = FontWeights.SemiBold, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
        var mark = new IconGlyph { Symbol = "checkmark", Width = 11, Height = 11, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
        var face = new Grid(); face.Children.Add(digits); face.Children.Add(mark); badge.Child = face; row.Children.Add(badge);
        var labels = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        var heading = new WrapPanel(); var name = Text(title, 13.5, true); heading.Children.Add(name); labels.Children.Add(heading);
        var detail = Text("", 12); detail.LineHeight = 17; detail.Margin = new Thickness(0, 2, 0, 0);
        detail.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary"); Identify(detail, "guide.codexSetup." + id + ".state", "");
        AutomationProperties.SetLiveSetting(detail, AutomationLiveSetting.Polite); labels.Children.Add(detail);
        Grid.SetColumn(labels, 1); row.Children.Add(labels);
        var action = new Button { Padding = new Thickness(12, 4, 12, 4), Margin = new Thickness(10, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center, Visibility = Visibility.Collapsed };
        if (compact) { action.Height = 26; action.MinHeight = 26; action.Padding = new Thickness(10, 2, 10, 2); }
        Identify(action, "guide.codexSetup." + id + ".action", ""); editors.Add(action);
        Grid.SetColumn(action, 2); row.Children.Add(action);
        host.Children.Add(row);
        Button? info = null; Border? box = null;
        if (hint != null)
        {
            // How to check for an update yourself waits behind ⓘ.
            box = new Border { CornerRadius = new CornerRadius(8), Padding = new Thickness(11, 9, 11, 9), Margin = new Thickness(36, 8, 0, 0), Visibility = Visibility.Collapsed };
            box.SetResourceReference(Border.BackgroundProperty, "SettingsInfoFill");
            var body = Text(hint, 12); body.LineHeight = 17; body.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary"); box.Child = body;
            info = InfoToggle(title, box); heading.Children.Add(info); host.Children.Add(box);
        }
        return new SetupStep(number, host, badge, digits, mark, detail, action, info, box);
    }
    /// A step's badge (`number`, `active`, `checking`, `done`, `attention`), state and button.
    private void Show(SetupStep step, string badge, string detail, string? action, bool primary)
    {
        var (fill, ink) = badge switch
        {
            "done" => ("SettingsSuccessFill", "SettingsSuccessText"), "attention" => ("SettingsNoticeFill", "SettingsNoticeText"),
            "active" => ("SettingsChipOn", "SettingsChipOnText"), _ => ("SettingsFill", "SettingsSecondary")
        };
        step.Badge.SetResourceReference(Border.BackgroundProperty, fill);
        step.Number.SetResourceReference(TextBlock.ForegroundProperty, ink); step.Mark.SetResourceReference(IconGlyph.InkProperty, ink);
        bool check = badge == "done"; step.Mark.Visibility = check ? Visibility.Visible : Visibility.Collapsed; step.Number.Visibility = check ? Visibility.Collapsed : Visibility.Visible;
        step.Number.Text = badge switch { "attention" => "!", "checking" => "…", _ => step.Digit };
        step.Detail.Text = detail; AutomationProperties.SetName(step.Detail, detail);
        step.Action.Visibility = action == null ? Visibility.Collapsed : Visibility.Visible;
        if (action != null)
        {
            step.Action.Content = action; AutomationProperties.SetName(step.Action, action);
            if (primary) step.Action.Style = (Style)FindResource("SettingsProminentButton"); else step.Action.ClearValue(StyleProperty);
        }
    }
    /// Codex Desktop's own start entry; it shows an available update in its lower-left corner.
    internal const string CodexApplication = @"shell:AppsFolder\OpenAI.Codex_2p2nqsd0c76g0!App";
    /// Codex's own page, for a computer that runs the Codex CLI without Codex Desktop.
    internal const string CodexPage = "https://developers.openai.com/codex/app";
    private bool Start(string target)
    {
        if (start != null) return start(target);
        try { using var process = System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(target) { UseShellExecute = true }); return process != null; }
        catch (Exception error) when (error is System.ComponentModel.Win32Exception or InvalidOperationException) { return false; }
    }
    /// Codex's settings with the floating guide beside them, as Settings → Remote opens them.
    private void OpenCodexSettings()
    {
        if (engine is not { IsConnectionClosed: false } client) return;
        var window = Window.GetWindow(this);
        var area = window == null ? System.Windows.Forms.Screen.PrimaryScreen!.WorkingArea
            : System.Windows.Forms.Screen.FromHandle(new System.Windows.Interop.WindowInteropHelper(window).Handle).WorkingArea;
        CodexHooksGuideFloat.Open(client, ui, window?.Resources ?? Resources, area);
        if (!Start("codex://settings")) CodexHooksGuideFloat.Current?.Close();
    }
    private async Task RetryCodexHooks()
    {
        if (engine == null) return;
        try { await engine.SendAsync("retryCodexHooks"); }
        catch (Exception error) when (error is System.IO.IOException or EngineCommandException or OperationCanceledException) { issue.Text = ui.Text("windows.settings.apply_failed"); }
    }
    private string VersionTitle(GuideRelease release) =>
        ui.Has("whats_new.version") ? ui.Text("whats_new.version").Replace("%@", release.Version, StringComparison.Ordinal) : release.Title;
    private Border Card(UIElement child, Thickness padding)
    {
        var card = new Border { CornerRadius = new CornerRadius(12), BorderThickness = new Thickness(1), Padding = padding, Child = child, Margin = new Thickness(0, 0, 0, 22) };
        card.SetResourceReference(Border.BackgroundProperty, "SettingsCard"); card.SetResourceReference(Border.BorderBrushProperty, "SettingsCardBorder");
        return card;
    }
    /// A highlight with only its title; the explanation opens under it from the info button.
    /// A blocked sign-in item still says so in place, and the item's own switch stays.
    private StackPanel InfoFeatureRow(GuideItem item, bool large, bool updateNote = false)
    {
        string suffix = updateNote ? "" : "." + item.Title.GetHashCode().ToString("x");
        UIElement? control = item.Control switch
        {
            "openAtLogin" => Login(item.Title, "guide.control.openAtLogin" + suffix),
            "showAppButtons" => Switch(item.Title, "guide.control.showAppButtons" + suffix, () => session.Current.ShowAppButtons, value => Preference(p => p with { ShowAppButtons = value })),
            "showEmbeddedSessions" => EmbeddedControl(item.Title, item.Detail),
            _ => PaneLink(item, updateNote)
        };
        double size = large ? 40 : 28;
        var host = new StackPanel();
        var row = new Grid();
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto }); row.ColumnDefinitions.Add(new ColumnDefinition()); row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var tile = FeatureSymbol(item.Symbol, size); tile.Margin = new Thickness(0, 0, large ? 14 : 12, 0); row.Children.Add(tile);
        var labels = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        var heading = new TitleWithInfo();
        var title = Text(item.Title, large ? 13.5 : 13, large); heading.Children.Add(title);
        var box = new Border { CornerRadius = new CornerRadius(8), Padding = new Thickness(11, 9, 11, 9), Margin = new Thickness(size + (large ? 14 : 12), 8, 0, 0), Visibility = Visibility.Collapsed };
        box.SetResourceReference(Border.BackgroundProperty, "SettingsInfoFill");
        string detail = item.Control == "openAtLogin" ? ui.Text("windows.settings.open_at_login_detail") : item.Detail;
        var body = Text(detail, 12); body.LineHeight = 17; body.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary"); box.Child = body;
        heading.Children.Add(InfoToggle(item.Title, box));
        labels.Children.Add(heading);
        if (item.Control == "openAtLogin")
        {
            var problem = Text("", 11.5); problem.SetResourceReference(TextBlock.ForegroundProperty, "SettingsWarning");
            refresh.Add(() => { string blocked = StartupDetail(); problem.Text = blocked; problem.Visibility = blocked.Length > 0 ? Visibility.Visible : Visibility.Collapsed; });
            labels.Children.Add(problem);
        }
        Grid.SetColumn(labels, 1); row.Children.Add(labels);
        if (control is FrameworkElement end) { end.VerticalAlignment = VerticalAlignment.Center; Grid.SetColumn(end, 2); row.Children.Add(end); }
        host.Children.Add(row); host.Children.Add(box); return host;
    }
    /// "Settings ›" at the end of a highlight whose setting lives on a page.
    private Button? PaneLink(GuideItem item, bool updateNote = false)
    {
        // The engine sends localized titles and details. Some highlights share a control but lead to different pages.
        string? pane = item.Control switch
        {
            "openExpandedPanel" when item.Title == ui.Text("whats_new.click_to_open") => "position",
            "openExpandedPanel" => "expandedPanel", "openCollapsedBar" => "collapsedBar", "openAppearance" => "appearance",
            "useMenuBar" or "openCollapseExpand" => "position", "openNotifications" => "notifications",
            "openModules" => "modules", "openCollaboration" => "collaboration",
            null when item.Title == ui.Text("whats_new.free_move") || item.Title == ui.Text("whats_new.screen_position") => "position",
            _ => null
        };
        if (pane == null) return null;
        var content = new StackPanel { Orientation = Orientation.Horizontal };
        var text = Text(ui.Text("whats_new.open_settings"), 12.5); text.SetResourceReference(TextBlock.ForegroundProperty, "SettingsLinkText"); content.Children.Add(text);
        var chevron = new IconGlyph { Symbol = "chevron.right", Width = 9, Height = 9, Margin = new Thickness(3, 1, 0, 0), VerticalAlignment = VerticalAlignment.Center };
        chevron.SetResourceReference(IconGlyph.InkProperty, "SettingsLinkText"); content.Children.Add(chevron);
        var linkStyle = (Style)FindResource("SettingsLink");
        var button = new Button { Style = linkStyle, ContentTemplate = null, Content = content, Cursor = Cursors.Hand, Margin = new Thickness(8, 0, 0, 0) };
        string openLabel = ui.Text("whats_new.open_settings_label").Replace("%@", item.Title, StringComparison.Ordinal);
        Identify(button, "guide.control." + (item.Control ?? pane), openLabel);
        if (item.Control == "useMenuBar")
        {
            if (updateNote) editors.Add(button);
            bool? displayedMode = null;
            refresh.Add(() =>
            {
                bool taskbar = session.Current.TaskbarMode;
                if (displayedMode == taskbar) return;
                displayedMode = taskbar;
                if (updateNote && !taskbar)
                {
                    string label = ui.Text("windows.whats_new.use_taskbar");
                    button.ClearValue(StyleProperty); button.ClearValue(ContentControl.ContentTemplateProperty);
                    button.ClearValue(CursorProperty); button.Content = label;
                    AutomationProperties.SetName(button, label);
                }
                else
                {
                    text.Text = ui.Text(taskbar ? "windows.whats_new.customize_taskbar" : "whats_new.open_settings");
                    button.Style = linkStyle; button.ContentTemplate = null; button.Cursor = Cursors.Hand; button.Content = content;
                    AutomationProperties.SetName(button, taskbar ? text.Text : openLabel);
                }
            });
            button.Click += async (_, _) =>
            {
                if (session.Current.TaskbarMode) settings("collapsedBar");
                else if (updateNote) await Edit(() => Preference(GuideControls.UseTaskbar));
                else settings(pane);
            };
        }
        else button.Click += (_, _) => settings(pane);
        return button;
    }
    private Button InfoToggle(string title, Border box)
    {
        var glyph = new IconGlyph { Symbol = "info.circle", Width = 14, Height = 14 }; glyph.SetResourceReference(IconGlyph.InkProperty, "SettingsSecondary");
        var button = new Button { Style = (Style)FindResource("SettingsSidebarButton"), Width = 22, Height = 22, Padding = new Thickness(0), Margin = new Thickness(3, -2, 0, -2), Content = glyph, VerticalAlignment = VerticalAlignment.Center };
        Identify(button, "guide.info." + title.GetHashCode().ToString("x"), ui.Text("main.info").Replace("%@", title, StringComparison.Ordinal));
        AutomationProperties.SetItemStatus(button, ui.Text("main.info_hidden"));
        button.Click += (_, _) =>
        {
            bool show = box.Visibility != Visibility.Visible; box.Visibility = show ? Visibility.Visible : Visibility.Collapsed;
            glyph.SetResourceReference(IconGlyph.InkProperty, show ? "SettingsPrimary" : "SettingsSecondary");
            AutomationProperties.SetItemStatus(button, ui.Text(show ? "main.info_shown" : "main.info_hidden"));
        };
        return button;
    }
    private CheckBox EmbeddedControl(string title, string detail)
    {
        var check = Switch(title, "guide.control.showEmbeddedSessions", () => GuideControls.ShowsEmbedded(session.Current),
            value => Preference(p => GuideControls.SetEmbedded(p, value)));
        AutomationProperties.SetHelpText(check, detail); return check;
    }
    /// Help, as on the Mac: three ways in (the welcome guide, the user guide,
    /// an issue), then what each mark means, one topic at a time.
    internal void Support()
    {
        Reset();
        // The icon and thanks over a faint wash of the three services' colors, as on the Mac.
        var thanks = new DockPanel { Margin = new Thickness(20, 18, 20, 18) };
        thanks.Children.Add(new DecorativeImage { Width = 60, Height = 60, Margin = new Thickness(0, 0, 16, 0), Stretch = Stretch.Uniform,
            Source = BitmapFrame.Create(new Uri(Path.Combine(AppContext.BaseDirectory, "Assets/Pacer.ico"))),
            Effect = new System.Windows.Media.Effects.DropShadowEffect { BlurRadius = 12, ShadowDepth = 2, Direction = 270, Opacity = 0.25 } });
        var thanksText = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        thanksText.Children.Add(Text(ui.Text("support.thanks.title"), 17, true)); var thanksDetail = Text(ui.Text("support.thanks.detail"), 12.5); thanksDetail.Margin = new Thickness(0, 5, 0, 0); thanksDetail.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary"); thanksText.Children.Add(thanksDetail);
        thanks.Children.Add(thanksText); Identify(thanks, "support.thanks", ui.Text("support.thanks.title"));
        var wash = new LinearGradientBrush { StartPoint = new Point(0, 0), EndPoint = new Point(1, 1) };
        wash.GradientStops.Add(new GradientStop(Color.FromArgb(41, 102, 205, 187), 0)); wash.GradientStops.Add(new GradientStop(Color.FromArgb(31, 255, 164, 119), .5)); wash.GradientStops.Add(new GradientStop(Color.FromArgb(41, 126, 150, 255), 1));
        var hero = new Border { CornerRadius = new CornerRadius(14), BorderThickness = new Thickness(1), Margin = new Thickness(0, 0, 0, 12), Child = new Border { CornerRadius = new CornerRadius(13), Background = wash, Child = thanks } };
        hero.SetResourceReference(Border.BackgroundProperty, "SettingsCard"); hero.SetResourceReference(Border.BorderBrushProperty, "SettingsCardBorder");
        Children.Add(hero);
        var star = Link("support.star.action", "star"); Prominent(star, "star");
        Button? copy = null; copy = Button(ui.Text("support.share.copy"), "support.copy", () => _ = Copy(copy!, catalog.Links["repository"], "support.share.copy", "link"));
        WithGlyph(copy, "link", ui.Text("support.share.copy"));
        var send = Button(ui.Text("support.share.action"), "support.share", () =>
        {
            var window = Window.GetWindow(this);
            if (window == null || !(share ??= new()).Show(new WindowInteropHelper(window).Handle, catalog, ui)) issue.Text = ui.Text("windows.support.share_unavailable");
        });
        // The donation platform by its own name, as on the Mac.
        WithGlyph(send, "square.and.arrow.up", ui.Text("support.share.action"));
        var donate = Link("support.coffee.title", "donate"); WithGlyph(donate, "cup.and.saucer", "Buy Me a Coffee"); AutomationProperties.SetName(donate, "Buy Me a Coffee");
        var coffeeActions = new List<Button> { donate };
        string? file = catalog.SupportCode;
        if (file != null && file == Path.GetFileName(file))
        {
            string imageFile = Path.Combine(AppContext.BaseDirectory, "CodexPacerPortable_PacerCore.resources", file);
            if (File.Exists(imageFile))
            {
                var button = Button(ui.Text("support.code.wechat"), "support.wechat", () => { if (code != null) code.IsOpen = !code.IsOpen; });
                WithGlyph(button, "qrcode", ui.Text("support.code.wechat")); coffeeActions.Insert(0, button);
                var content = CodeCard(imageFile, ui.Text("support.code.wechat_hint"), "support.wechat.panel");
                code = new Popup { PlacementTarget = button, Placement = PlacementMode.Bottom, StaysOpen = false, Child = content };
                content.PreviewKeyDown += (_, args) => { if (args.Key == Key.Escape) { code.IsOpen = false; button.Focus(); args.Handled = true; } };
                WindowRendering.Prepare(code); code.Opened += (_, _) => content.Focus();
            }
        }
        // Three ways to help back side by side, their buttons pinned to the bottom so the cards line up.
        var cards = new Grid { Margin = new Thickness(0, 0, 0, 12) };
        foreach (var (card, column) in new[] {
            (SupportCard("support.star", "star.fill", Color.FromRgb(245, 173, 28), star), 0),
            (SupportCard("support.share", "square.and.arrow.up", Color.FromRgb(51, 168, 115), send, copy), 2),
            (SupportCard("support.coffee", "cup.and.saucer", Color.FromRgb(158, 107, 69), coffeeActions.ToArray()), 4) })
        {
            if (column > 0) cards.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(12) });
            cards.ColumnDefinitions.Add(new ColumnDefinition()); Grid.SetColumn(card, column); cards.Children.Add(card);
        }
        Children.Add(cards);
        var feedbackTitle = Text(ui.Text("main.support.feedback"), 12, true); feedbackTitle.Margin = new Thickness(4, 10, 0, 8); feedbackTitle.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary");
        Children.Add(feedbackTitle);
        var rows = new List<UIElement> { FeedbackRow(Link("support.star.feature", "feature"), "lightbulb", Color.FromRgb(250, 194, 51)),
            FeedbackRow(Link("support.star.bug", "bug"), "ladybug", Color.FromRgb(240, 92, 84)) };
        if (catalog.QqGroup is { Length: > 0 } group && ui.Has("support.qq.title")) rows.Add(QqGroupRow(group, catalog.QqCode));
        Children.Add(Group(0, rows.ToArray()));
    }
    /// One way to help: its tile, name and a sentence, then full-width buttons at the bottom.
    private Border SupportCard(string key, string symbol, Color tint, params Button[] actions)
    {
        var layout = new DockPanel { LastChildFill = false };
        var top = new StackPanel(); DockPanel.SetDock(top, Dock.Top);
        var tile = GuideArt.Tile(symbol, tint, 30); tile.HorizontalAlignment = HorizontalAlignment.Left; top.Children.Add(tile);
        var title = Text(ui.Text(key + ".title"), 13.5, true); title.Margin = new Thickness(0, 12, 0, 0); top.Children.Add(title);
        var detail = Text(ui.Text(key + ".detail"), 12); detail.Margin = new Thickness(0, 4, 0, 14); detail.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary"); top.Children.Add(detail);
        layout.Children.Add(top);
        var buttons = new StackPanel(); DockPanel.SetDock(buttons, Dock.Bottom);
        foreach (var action in actions) { action.Margin = new Thickness(0, 6, 0, 0); action.HorizontalAlignment = HorizontalAlignment.Stretch; action.MinHeight = 28; action.FontSize = 12.5; buttons.Children.Add(action); }
        layout.Children.Add(buttons);
        var card = new Border { CornerRadius = new CornerRadius(14), BorderThickness = new Thickness(1), Padding = new Thickness(14), Child = layout };
        card.SetResourceReference(Border.BackgroundProperty, "SettingsCard"); card.SetResourceReference(Border.BorderBrushProperty, "SettingsCardBorder");
        AutomationProperties.SetName(card, ui.Text(key + ".title")); return card;
    }
    /// The QQ group: its number, a copy button and its code on request, as on the Mac.
    private Grid QqGroupRow(string number, string? file)
    {
        var row = new Grid { Margin = new Thickness(14, 8, 14, 8) };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto }); row.ColumnDefinitions.Add(new ColumnDefinition()); row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var tile = GuideArt.Tile("person.2", Color.FromRgb(0x12, 0xB7, 0xF5), 22); tile.Margin = new Thickness(0, 0, 10, 0); row.Children.Add(tile);
        var labels = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        labels.Children.Add(Text(ui.Text("support.qq.title")));
        var detail = Text(ui.Text("support.qq.number").Replace("%@", number, StringComparison.Ordinal), 11.5); detail.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary"); labels.Children.Add(detail);
        Grid.SetColumn(labels, 1); row.Children.Add(labels);
        var actions = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        Button? copy = null; copy = Button(ui.Text("support.qq.copy"), "support.qq.copy", () => _ = Copy(copy!, number, "support.qq.copy"));
        actions.Children.Add(copy);
        // Core's resources sit beside the engine, so the code was never found next to the app.
        string? image = file != null && file == Path.GetFileName(file)
            ? new[] { AppContext.BaseDirectory, Path.Combine(AppContext.BaseDirectory, "Engine") }
                .Select(folder => Path.Combine(folder, "CodexPacerPortable_PacerCore.resources", file)).FirstOrDefault(File.Exists)
            : null;
        if (image != null && File.Exists(image))
        {
            Popup? popup = null;
            var show = Button(ui.Text("support.qq.code"), "support.qq.code", () => { if (popup != null) popup.IsOpen = !popup.IsOpen; }); show.Margin = new Thickness(6, 3, 0, 3);
            WithGlyph(show, "qrcode", ui.Text("support.qq.code"));
            var content = CodeCard(image, ui.Text("support.qq.hint"), "support.qq.panel");
            popup = new Popup { PlacementTarget = show, Placement = PlacementMode.Bottom, StaysOpen = false, Child = content };
            content.PreviewKeyDown += (_, args) => { if (args.Key == Key.Escape) { popup.IsOpen = false; show.Focus(); args.Handled = true; } };
            WindowRendering.Prepare(popup); popup.Opened += (_, _) => content.Focus();
            qqCode = popup; actions.Children.Add(show);
        }
        Grid.SetColumn(actions, 2); row.Children.Add(actions);
        AutomationProperties.SetName(row, ui.Text("support.qq.title") + " " + detail.Text);
        return row;
    }
    /// A QR code on white with its hint under it; the card itself takes focus so Escape closes it.
    private Border CodeCard(string image, string hint, string id)
    {
        var content = new StackPanel { Margin = new Thickness(12) };
        content.Children.Add(new Image { Source = BitmapFrame.Create(new Uri(image)), Width = 220, Height = 220, Stretch = Stretch.Uniform });
        var line = Text(hint, 12); line.Foreground = Brushes.Black; line.HorizontalAlignment = HorizontalAlignment.Center; line.Margin = new Thickness(0, 6, 0, 0); content.Children.Add(line);
        var card = new Border { Background = Brushes.White, CornerRadius = new CornerRadius(10), Child = content, Focusable = true, FocusVisualStyle = null };
        Identify(card, id, hint); return card;
    }
    /// A feedback form opened in the browser: tile, title and a chevron.
    private Grid FeedbackRow(Button link, string symbol, Color tint)
    {
        var line = new Grid();
        line.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto }); line.ColumnDefinitions.Add(new ColumnDefinition()); line.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var tile = GuideArt.Tile(symbol, tint, 22); tile.Margin = new Thickness(0, 0, 10, 0); tile.VerticalAlignment = VerticalAlignment.Center; line.Children.Add(tile);
        var title = Text(AutomationProperties.GetName(link), 13); Grid.SetColumn(title, 1); line.Children.Add(title);
        var arrow = new IconGlyph { Symbol = "arrow.up.right", Width = 11, Height = 11, VerticalAlignment = VerticalAlignment.Center }; arrow.SetResourceReference(IconGlyph.InkProperty, "SettingsSecondary");
        Grid.SetColumn(arrow, 2); line.Children.Add(arrow);
        link.Style = (Style)FindResource("SettingsRowButton"); link.ContentTemplate = null; link.Content = line;
        var row = new Grid(); row.Children.Add(link); return row;
    }
    /// A tile, the title over its detail, then the row's actions in one line.
    private Grid SupportRow(string key, string symbol, Color tint, params Button[] actions)
    {
        var row = new Grid { Margin = new Thickness(12, 10, 12, 12) };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto }); row.ColumnDefinitions.Add(new ColumnDefinition());
        var tile = GuideArt.Tile(symbol, tint, 26); tile.Margin = new Thickness(0, 0, 12, 0); tile.VerticalAlignment = VerticalAlignment.Top; row.Children.Add(tile);
        var content = new StackPanel(); content.Children.Add(Text(ui.Text(key + ".title")));
        var detail = Text(ui.Text(key + ".detail"), 11); detail.Margin = new Thickness(0, 2, 0, 8); content.Children.Add(detail);
        var line = new WrapPanel();
        foreach (var action in actions) { action.Margin = new Thickness(0, 0, 8, 4); line.Children.Add(action); }
        content.Children.Add(line); Grid.SetColumn(content, 1); row.Children.Add(content); return row;
    }
    private static void WithGlyph(Button button, string symbol, string title)
    {
        var content = new StackPanel { Orientation = Orientation.Horizontal };
        var glyph = new IconGlyph { Symbol = symbol, Width = 13, Height = 13, Margin = new Thickness(0, 0, 5, 0), VerticalAlignment = VerticalAlignment.Center };
        glyph.SetBinding(IconGlyph.InkProperty, new System.Windows.Data.Binding(nameof(Control.Foreground)) { Source = button });
        var label = new TextBlock { Text = title, VerticalAlignment = VerticalAlignment.Center };
        label.SetBinding(TextBlock.ForegroundProperty, new System.Windows.Data.Binding(nameof(Control.Foreground)) { Source = button });
        // The shared button template renders text content; this content is the glyph and its label.
        content.Children.Add(glyph); content.Children.Add(label); button.ContentTemplate = null; button.Content = content;
    }
    /// The page's one invitation is the prominent button, as on the Mac pane.
    private void Prominent(Button button, string symbol)
    {
        button.Style = (Style)FindResource("SettingsProminentButton"); WithGlyph(button, symbol, AutomationProperties.GetName(button));
    }
    /// Copies, then says so for two seconds; a button with a symbol shows a check meanwhile, as on the Mac.
    private async Task Copy(Button button, string value, string idleKey, string? symbol = null)
    {
        void Show(string text, string? glyph)
        {
            if (glyph != null) WithGlyph(button, glyph, text); else button.Content = text;
            AutomationProperties.SetName(button, text);
        }
        try
        {
            copyLink(value); int revision = ++copyRevision;
            Show(ui.Text("support.share.copied"), symbol == null ? null : "checkmark");
            await Task.Delay(TimeSpan.FromSeconds(2));
            if (IsLoaded && revision == copyRevision) Show(ui.Text(idleKey), symbol);
        }
        catch (System.Runtime.InteropServices.COMException) { issue.Text = ui.Text("windows.pages.copy_failed"); }
    }
    internal Popup? SupportCodePopup => code;
    /// Collapses a text that has nothing to say.
    private sealed class EmptyCollapses : System.Windows.Data.IValueConverter
    {
        internal static readonly EmptyCollapses Instance = new();
        public object Convert(object value, Type targetType, object parameter, System.Globalization.CultureInfo culture) => value is string { Length: > 0 } ? Visibility.Visible : Visibility.Collapsed;
        public object ConvertBack(object value, Type targetType, object parameter, System.Globalization.CultureInfo culture) => throw new NotSupportedException();
    }
    private Popup? qqCode;
    internal Popup? QqCodePopup => qqCode;

    /// A highlight's title and its ⓘ, as the Mac's HStack: the title wraps in the room the
    /// button leaves, so the button stays beside it even beside a wide action.
    private sealed class TitleWithInfo : Panel
    {
        protected override Size MeasureOverride(Size available)
        {
            if (InternalChildren.Count < 2) { foreach (UIElement child in InternalChildren) child.Measure(available); return InternalChildren.Count == 0 ? default : InternalChildren[0].DesiredSize; }
            UIElement title = InternalChildren[0], info = InternalChildren[1];
            info.Measure(available);
            title.Measure(new Size(Math.Max(0, available.Width - info.DesiredSize.Width), available.Height));
            return new Size(title.DesiredSize.Width + info.DesiredSize.Width, Math.Max(title.DesiredSize.Height, info.DesiredSize.Height));
        }
        protected override Size ArrangeOverride(Size final)
        {
            double x = 0;
            foreach (UIElement child in InternalChildren)
            {
                var size = child.DesiredSize;
                child.Arrange(new Rect(x, (final.Height - size.Height) / 2, size.Width, size.Height));
                x += size.Width;
            }
            return final;
        }
    }
}
