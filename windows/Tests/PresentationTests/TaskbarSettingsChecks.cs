using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Automation.Provider;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using CodexPacer.Windows;
using Ellipse = System.Windows.Shapes.Ellipse;

internal static class TaskbarSettingsChecks
{
    private const string Primary = "compact.tray.primary";

    internal static async Task Run(string language, bool dark)
    {
        const string island = """{ "version":1, "leading":["tps"], "trailing":["warnings"], "quotas":{}, "warnings":["ssh"] }""";
        var savedPlace = new IslandPlacement(IslandEdge.Left, 0, .6);
        var starting = new DesktopPreferences { LastSettingsPane = "position", SettingsLayoutTab = "expandedPanel", DisplayMode = "floating",
            IslandPlacement = savedPlace, IslandHideMode = "idle", IslandExpandMode = "click", CompactBarConfiguration = island, WarningKinds = ["ssh"] };
        await using var engine = new EngineClient();
        await engine.StartAsync(Path.Combine(AppContext.BaseDirectory, "Engine/PacerEngine.exe"), true, language, referenceFixture: true, demoCodexWindows: true);
        await Wait(() => engine.LatestSnapshot?.CompactContext != null, "The reference fixture publishes compact context");
        var noProviders = await NativeCompactBar.Taskbar.ReadAsync(new(), language, []);
        Check(noProviders.Settings is { Quotas.Count: 0 } none && none.Leading.Concat(none.Trailing).SequenceEqual(["activity", "warnings"]),
            "With no service on, Core's menu bar default keeps the activity badge and warnings without a quota");
        var session = new PreferencesSession(starting, _ => Task.CompletedTask, _ => true, p => PreferencesAcknowledgement.ValidateAsync(engine, p));
        var ui = UiText.For(language == "zh-Hans");
        var registry = new RegistryFixture();
        var window = new SettingsWindow(ui, session, new Startup(), true, dark, engine, taskbarPromotionSource: registry) { IsHitTestVisible = false, ShowActivated = false };
        try
        {
            await CheckTrayEdits(ui, window.Resources, engine.LatestSnapshot!);
            window.Show(); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            var cards = Descendants(window).OfType<RadioButton>().Where(card => card.GroupName == "settings.position.modes").ToArray();
            Check(cards.Select(AutomationProperties.GetAutomationId).SequenceEqual(["settings.position.island", "settings.position.free", "settings.position.taskbar"]),
                "Position presents Island, Free Move and Taskbar in order");
            var taskbar = cards[2];
            var display = Find<ComboBox>(window, "settings.position.display");
            var memory = Find<CheckBox>(window, "settings.position.memory");
            var reset = Find<Button>(window, "settings.position.reset");
            var fullscreen = Find<CheckBox>(window, "settings.position.fullscreen");
            var detail = Descendants(window).OfType<TextBlock>().Single(text => text.Text == ui.Text("menu_bar.fullscreen_detail"));
            var link = Find<Button>(window, "settings.position.taskbar_link");
            var hint = Find<TaskbarPromotionHint>(window, "settings.position.taskbar_hidden");
            Check(display.IsVisible && memory.IsVisible && reset.IsVisible && fullscreen.IsVisible && !detail.IsVisible && !link.IsVisible && registry.Signal == null,
                "Island mode shows the position controls without a fullscreen subtitle and leaves the registry watcher off");
            Check(Descendants(taskbar).OfType<CompactQuotaGlyph>().Any(glyph => glyph.Taskbar != null && glyph.RingCount == 1),
                "The Taskbar choice illustrates the tray with a quota ring");
            Check(Find<TextBlock>(window, "settings.subtitle").Text == ui.Text("windows.position_subtitle"), "Position's subtitle names the taskbar");
            ((ISelectionItemProvider)new RadioButtonAutomationPeer(taskbar).GetPattern(PatternInterface.SelectionItem)).Select();
            await Wait(() => session.Current.TaskbarMode && link.IsEnabled, "Selecting Taskbar saves the mode");
            Check(taskbar.IsChecked == true && !display.IsVisible && !memory.IsVisible && !reset.IsVisible && fullscreen.IsVisible && detail.IsVisible
                && link.IsVisible && Equals(link.Content, ui.Text("menu_bar.open_layout")) && link.Foreground is SolidColorBrush linkInk
                && linkInk.Color == ((SolidColorBrush)window.Resources["SettingsAccentText"]).Color
                && Descendants(window).OfType<TextBlock>().Any(text => text.IsVisible && text.Text == ui.Text("windows.taskbar_link")),
                "Taskbar replaces the three position rows with the labeled Layout link and explains fullscreen alerts");
            Check(session.Current.DisplayMode == "floating" && session.Current.IslandPlacement == savedPlace
                && session.Current.IslandHideMode == "idle" && session.Current.IslandExpandMode == "click", "Entering Taskbar preserves the island preferences");
            registry.Set(0);
            await Wait(() => hint.IsVisible, "A hidden notification-area icon shows the promotion hint");
            window.UpdateLayout();
            double Top(FrameworkElement control) => control.TranslatePoint(new Point(), window).Y;
            Check(Top(taskbar) < Top(hint) && Top(hint) < Top(link) && Top(link) < Top(fullscreen),
                "The hidden-icon hint comes between the mode cards and the link, with fullscreen last");
            Check(Find<Button>(window, "settings.position.taskbar_settings").IsVisible, "The hint includes the taskbar settings button");
            registry.Set(1);
            await Wait(() => !hint.IsVisible, "Promoting the icon removes the hint immediately");

            Invoke(link);
            try
            {
                await Wait(() => session.Current.LastSettingsPane == "layout" && session.Current.SelectedLayoutTab == "collapsedBar"
                    && session.Current.TaskbarConfiguration != null && FindOrNull<Button>(window, "compact.component.quotaComponent.toggle")?.IsEnabled == true,
                    "The link opens the Taskbar editor and saves its fresh projection");
            }
            catch (TimeoutException error)
            {
                var toggle = FindOrNull<Button>(window, "compact.component.quotaComponent.toggle");
                throw new TimeoutException(error.Message + $" (pane={session.Current.LastSettingsPane}, tab={session.Current.SelectedLayoutTab}, "
                    + $"saved={session.Current.TaskbarConfiguration != null}, toggle={(toggle == null ? "missing" : toggle.IsEnabled ? "enabled" : "disabled")}, "
                    + $"taskbarFailure={NativeCompactBar.Taskbar.HasFailure}, pending={NativeCompactBar.Taskbar.LastPending}, last={ShellProjection.LastFailure ?? "none"})", error);
            }
            Check(registry.Signal == null, "Leaving Position disposes its registry watcher");
            window.UpdateLayout();
            var tab = Find<RadioButton>(window, "settings.layout.tab.collapsedBar");
            Check(Equals(tab.Content, ui.Text("windows.taskbar")) && tab.IsChecked == true
                && AutomationProperties.GetName(tab) == ui.Text("settings.pane.collapsed")
                && Find<TextBlock>(window, "settings.subtitle").Text == ui.Text("windows.taskbar_layout_subtitle"), "The Layout tab and subtitle describe Taskbar");
            var tiles = Descendants(window).OfType<Button>().Select(AutomationProperties.GetAutomationId)
                .Where(id => id.StartsWith("compact.component.", StringComparison.Ordinal) && id.EndsWith(".toggle", StringComparison.Ordinal)).ToHashSet();
            Check(tiles.SetEquals(["compact.component.activity.toggle", "compact.component.quotaComponent.toggle", "compact.component.warnings.toggle"]),
                "The Taskbar library contains only activity, quota and warnings");
            var library = Descendants(window).OfType<UniformGrid>().Single(grid => FindOrNull<Button>(grid, "compact.component.activity") != null);
            Check(library.Columns == 2 && library.Children.Count == 3 && library.Parent is StackPanel { Children.Count: 1 }
                && !Descendants(library).OfType<TextBlock>().Any(text => AutomationProperties.GetHeadingLevel(text) == AutomationHeadingLevel.Level3),
                "All three Taskbar tiles share one two-column grid without category headings");
            bool Shows(string key) => Descendants(window).OfType<TextBlock>().Any(text => text.IsVisible && text.Text == ui.Text(key));
            Check(Shows("windows.taskbar_layout_hint") && !Shows("main.collapsed.subtitle")
                && ui.Text("windows.taskbar_layout_hint") == (language == "zh-Hans" ? "点图标查看设置。" : "Click an icon to see its settings."),
                "The hint only explains how to inspect an icon");
            var before = CompactBarSettings.Read(session.Current.TaskbarConfiguration)!;
            string[] rowIds = before.Leading.Concat(before.Trailing).ToArray();
            Check(before.Quotas.Count == 1 && rowIds.SequenceEqual(new[] { "activity" }.Concat(before.Quotas.Keys).Append("warnings")),
                "The editor starts from the filtered Core defaults");
            var editor = Descendants(window).OfType<CompactLayoutEditorView>().Single();
            var single = Find<RadioButton>(window, "compact.icons.single");
            var separate = Find<RadioButton>(window, "compact.icons.separate");
            var footer = Descendants(window).OfType<TextBlock>().Single(text => text.Text == ui.Text("layout.icons.single_detail"));
            Check(before.Icons == "single" && Shows("layout.icons") && single.IsVisible && single.IsChecked == true
                && separate.IsVisible && separate.IsChecked == false && Equals(single.Content, ui.Text("layout.icons.single"))
                && Equals(separate.Content, ui.Text("layout.icons.separate")) && Top(single) < Top(footer) && Top(footer) < Top(editor),
                "The Icons card above the preview starts at One Icon with its explanation");
            Check(FindOrNull<FrameworkElement>(editor, "compact.taskbar.row") == null && !Ids(editor, "compact.chip.").Any()
                && !Ids(editor, "compact.lane.").Any() && Ids(editor, "compact.tray.").SequenceEqual([Primary]),
                "Activity, quota and warnings share one preview icon without a pill, chips or lanes");
            Check(Descendants(editor).OfType<TaskbarIconFace>().Single().Width == 2 * TaskbarIconFace.LogicalSize,
                "The preview draws the primary icon at twice tray size");
            Invoke(Find<Button>(window, "compact.component.quotaComponent.toggle"));
            await Wait(() => CompactBarSettings.Read(session.Current.TaskbarConfiguration)?.Quotas.Count == 2
                && editor.IsEnabled && Descendants(editor).OfType<TaskbarIconFace>().Count() == 2, "Adding a quota adds a preview placeholder");
            Check(session.Current.CompactBarConfiguration == island, "The default projection and editor write preserve the island configuration byte for byte");
            var after = CompactBarSettings.Read(session.Current.TaskbarConfiguration)!;
            string[] quotas = after.Leading.Concat(after.Trailing).Where(after.Quotas.ContainsKey).ToArray();
            var primary = Find<Border>(editor, Primary);
            var extra = Find<Border>(editor, "compact.tray." + quotas[1]);
            var title = Find<TextBlock>(window, "compact.inspector.title");
            string QuotaTitle(int index) => ui.Text("layout.quota_component.numbered").Replace("%ld", index.ToString());
            Check(primary.Opacity == 1 && extra.Opacity == .4 && Equals(extra.ToolTip, QuotaTitle(2))
                && AutomationProperties.GetName(extra) == QuotaTitle(2) && TaskbarLayout.Icons(after).Length == 1,
                "The additional quota is faint with just its name and no extra tray icon");
            bool Selected(Border icon) => icon.BorderBrush is SolidColorBrush border && border.Color == ((SolidColorBrush)window.Resources["SettingsAccent"]).Color
                && icon.Background is SolidColorBrush { Color.A: 77 };
            InvokeIcon(primary);
            await Wait(() => Find<ComboBox>(window, "compact.singleTask").IsVisible && Selected(primary), "The primary icon selects activity");
            Check(Find<ComboBox>(window, "compact.multiRing").IsVisible && Find<RadioButton>(window, "compact.option.multiCore.count").IsVisible
                && Find<RadioButton>(window, "compact.option.endMark.on").IsVisible, "All four activity choices remain available");
            InvokeIcon(extra);
            await Wait(() => title.Text == QuotaTitle(2) && Selected(extra) && !Selected(primary), "The extra icon selects its own quota");
            Check(Find<RadioButton>(window, "compact.quota.track.one").IsVisible && !Ids(window, "compact.quota.show.").Any(),
                "The Taskbar quota inspector keeps tracking choices and omits Show");
            Invoke(Find<Button>(window, "compact.component.quotaComponent"));
            await Wait(() => title.Text == QuotaTitle(1) && Selected(primary) && !Selected(extra), "Quota 1 in the library highlights the primary icon");
            void Select(RadioButton choice) =>
                ((ISelectionItemProvider)new RadioButtonAutomationPeer(choice).GetPattern(PatternInterface.SelectionItem)).Select();
            Select(separate);
            await Wait(() => CompactBarSettings.Read(session.Current.TaskbarConfiguration)?.Icons == "separate" && editor.IsEnabled
                && separate.IsChecked == true && footer.Text == ui.Text("windows.taskbar_icons_separate_detail")
                && Ids(editor, "compact.tray.").SequenceEqual([Primary, "compact.tray." + quotas[0], "compact.tray." + quotas[1]]),
                "Selecting Separate Icons saves the edit, updates the footer and creates a chip for each quota");
            string? separateJson = session.Current.TaskbarConfiguration;
            var own = Find<Border>(editor, "compact.tray." + quotas[0]);
            var badge = Find<Border>(editor, Primary);
            Check(Selected(own) && !Selected(badge) && own.ContextMenu != null && badge.ContextMenu == null
                && own.Opacity == 1 && Find<Border>(editor, "compact.tray." + quotas[1]).Opacity == 1,
                "The selected first quota follows its own full-strength icon");
            InvokeIcon(badge);
            await Wait(() => Selected(badge) && Find<ComboBox>(window, "compact.singleTask").IsVisible, "Activity selects its own icon");
            Invoke(Find<Button>(window, "compact.component.warnings"));
            await Wait(() => Selected(badge) && Find<Button>(window, "compact.warnings.choose").IsVisible, "Warnings select the first separate icon");
            InvokeIcon(own);
            await Wait(() => Selected(own) && title.Text == QuotaTitle(1), "The first separate quota opens its inspector");
            Select(single);
            await Wait(() => CompactBarSettings.Read(session.Current.TaskbarConfiguration)?.Icons == "single" && editor.IsEnabled
                && single.IsChecked == true && footer.Text == ui.Text("layout.icons.single_detail")
                && Ids(editor, "compact.tray.").SequenceEqual([Primary, "compact.tray." + quotas[1]]),
                "Switching back saves One Icon and restores the footer and placeholder");
            primary = Find<Border>(editor, Primary);
            extra = Find<Border>(editor, "compact.tray." + quotas[1]);
            Check(Selected(primary) && title.Text == QuotaTitle(1) && extra.Opacity == .4 && session.Current.CompactBarConfiguration == island,
                "The selected quota returns to the primary chip and the island layout stays unchanged");
            InvokeIcon(extra);
            Invoke(Find<Button>(window, "compact.component.warnings"));
            await Wait(() => Find<Button>(window, "compact.warnings.choose").IsVisible && Selected(primary) && !Selected(extra),
                "Warnings in the library highlight the primary icon");

            // Saved number-only quotas still need rings in the tray.
            var snapshot = engine.LatestSnapshot!;
            var providers = NativeCompactBar.Providers(session.Current, snapshot);
            var legacy = await NativeCompactBar.Taskbar.ReadAsync(session.Current, language, providers, snapshot.CompactContext,
                action: new("quota", quotas[0], Field: "show", Value: "numberOnly"));
            var projected = await NativeCompactBar.Taskbar.ReadAsync(legacy.Apply(session.Current, taskbar: true), language, providers, snapshot.CompactContext);
            Check(projected.Settings!.Quotas[quotas[0]].Show == "numberOnly" && projected.Components.Single(component => component.Id == quotas[0]).Quota?.Rings.Length == 0
                && projected.TaskbarRingComponents?.Single(component => component.Id == quotas[0]).Quota?.Rings.Length > 0
                && session.Current.CompactBarConfiguration == island, "Tray faces receive rings for number-only quotas without changing either saved layout");

            await window.NavigateAsync("position");
            hint = Find<TaskbarPromotionHint>(window, "settings.position.taskbar_hidden");
            await Wait(() => registry.Signal != null, "Position resumes watching tray icons");
            uint quotaUid = TaskbarLayout.Icons(CompactBarSettings.Read(separateJson))[1].Uid;
            registry.Set(0, quotaUid);
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(!hint.IsVisible, "One Icon ignores a hidden quota icon left in the registry");
            hint.Refresh(session.Current with { TaskbarConfiguration = separateJson });
            await Wait(() => hint.IsVisible, "Separate Icons includes the first quota in the promotion hint");
            hint.Refresh(session.Current);
            await Wait(() => !hint.IsVisible, "Returning to One Icon stops watching the extra icons");
            await window.NavigateAsync("collapseExpand");
            var hide = Find<RadioButton>(window, "settings.collapseExpand.hide.idle");
            var expand = Find<RadioButton>(window, "settings.collapseExpand.expand.click");
            Check(!hide.IsVisible && !expand.IsVisible && Find<CheckBox>(window, "settings.collapseExpand.popups").IsVisible
                && Find<ComboBox>(window, "settings.collapseExpand.retention").IsVisible
                && Find<TextBlock>(window, "settings.subtitle").Text == ui.Text("windows.taskbar_collapse_subtitle")
                && !Descendants(window).OfType<CollapseExpandPreview>().Any(), "Taskbar keeps alerts and retention and removes island interactions from the page");

            string? taskbarLayout = session.Current.TaskbarConfiguration;
            await session.ChangeAsync(p => p with { TaskbarMode = false });
            await window.NavigateAsync("layout", "collapsedBar");
            Check(Equals(Find<RadioButton>(window, "settings.layout.tab.collapsedBar").Content, ui.Text("settings.pane.collapsed"))
                && Find<TextBlock>(window, "settings.subtitle").Text == ui.Text("layout.subtitle")
                && session.Current.TaskbarConfiguration == taskbarLayout, "Leaving Taskbar restores the collapsed-bar tab and keeps the Taskbar layout");
            // The page shows a placeholder until Core projects the island layout, then rebuilds with the editor.
            await Wait(() => FindOrNull<StackPanel>(window, "compact.lane.leading") != null, "The island editor appears once Core projects the collapsed bar");
            Check(Find<StackPanel>(window, "compact.lane.leading") != Find<StackPanel>(window, "compact.lane.trailing")
                && FindOrNull<StackPanel>(window, "compact.taskbar.row") == null && !Ids(window, "compact.tray.").Any()
                && !Ids(window, "compact.icons").Any() && !Shows("layout.icons.single_detail") && !Shows("windows.taskbar_icons_separate_detail")
                && Shows("main.collapsed.subtitle") && Descendants(window).OfType<TextBlock>().Any(text => AutomationProperties.GetHeadingLevel(text) == AutomationHeadingLevel.Level3),
                "The island editor keeps two lanes, the drag hint and library headings");
            await Wait(() => Find<Button>(window, "compact.component.quotaComponent.toggle").IsEnabled, "The island can add a quota");
            Invoke(Find<Button>(window, "compact.component.quotaComponent.toggle"));
            await Wait(() => FindOrNull<RadioButton>(window, "compact.quota.show.numberOnly") is { IsEnabled: true, IsVisible: true },
                "The island quota inspector offers its Show choices");
            var numberOnly = Find<RadioButton>(window, "compact.quota.show.numberOnly");
            ((ISelectionItemProvider)new RadioButtonAutomationPeer(numberOnly).GetPattern(PatternInterface.SelectionItem)).Select();
            await Wait(() => CompactBarSettings.Read(session.Current.CompactBarConfiguration)?.Quotas.Values.Single().Show == "numberOnly"
                && session.Current.TaskbarConfiguration == taskbarLayout, "The island saves Number without changing the Taskbar layout");
        }
        finally { window.AllowClose = true; window.Close(); }
    }

    private static async Task CheckTrayEdits(UiText ui, ResourceDictionary resources, EngineSnapshot snapshot)
    {
        const string first = "quota:00000000-0000-4000-8000-000000000001", second = "quota:00000000-0000-4000-8000-000000000002",
            third = "quota:00000000-0000-4000-8000-000000000003";
        List<CompactEdit> edits = [];
        List<string> selections = [];
        var editor = new CompactLayoutEditorView(ui, resources, edit => { edits.Add(edit); return Task.CompletedTask; }, taskbar: true);
        editor.ComponentSelected += selections.Add;
        var host = new Window { Content = editor, Width = 500, SizeToContent = SizeToContent.Height, ShowActivated = false };
        var idle = new EngineHeader(0, null, new Dictionary<string, int>(), null, null, null, false);
        var running = idle with { ActiveCount = 1, Orbit = new Dictionary<string, int> { ["codex"] = 1 } };
        void Preview(CompactProjection projection, EngineHeader header)
        {
            editor.Update(projection, docked: false, snapshot: snapshot with { Presentation = new([], 1, 1, 1, header) });
            host.UpdateLayout();
            CheckPreview(editor, projection, header);
        }
        async Task<CompactProjection> Show(string[] leading, string[] trailing)
        {
            var quota = new CompactQuotaSettings(new("codex", "5h"), null, "ringOnly", "remaining", "first");
            var quotas = leading.Concat(trailing).Where(id => id.StartsWith("quota:", StringComparison.Ordinal)).ToDictionary(id => id, _ => quota);
            string json = JsonSerializer.Serialize(new { version = 1, leading, trailing, quotas, warnings = Array.Empty<string>() }, PreferencesCodec.Json);
            var projection = await NativeCompactBar.Taskbar.ReadAsync(new() { TaskbarConfiguration = json }, ui.Language, ["codex"], snapshot.CompactContext);
            Preview(projection, idle);
            return projection;
        }
        try
        {
            host.Show();
            await Show([], []);
            var logo = Find<Border>(editor, Primary);
            Check(Ids(editor, "compact.tray.").SequenceEqual([Primary]) && Descendants(logo).OfType<Image>().Any()
                && !Descendants(editor).OfType<TextBlock>().Any(text => text.Text == ui.Text("layout.drop_here")),
                "An empty Taskbar layout shows only the primary logo without a drop target");
            var clock = Descendants(editor).OfType<TextBlock>().Single(text => text.IsVisible && text.Text.Contains('\n'));
            Check(clock.Parent is StackPanel system && system.Children.OfType<System.Windows.Shapes.Path>().Count() == 2
                && logo.TranslatePoint(new Point(logo.ActualWidth, 0), editor).X <= system.TranslatePoint(new Point(), editor).X,
                "The notification area ends with system icons and a two-line clock after Pacer");

            await Show([], ["warnings"]);
            InvokeIcon(Find<Border>(editor, Primary));
            await Show([first], ["warnings"]);
            InvokeIcon(Find<Border>(editor, Primary));
            Check(selections.SequenceEqual(["warnings", first]), "Without activity the primary selects the first quota, falling back to warnings");
            selections.Clear();

            var activityOnly = await Show([], ["activity"]);
            CheckIdleBadge(Find<Border>(editor, Primary), activityOnly, idle, running);
            editor.Update(activityOnly, docked: false); host.UpdateLayout();
            Check(Descendants(Find<Border>(editor, Primary)).OfType<Image>().Any(), "Activity waits for a header behind the logo");

            var layout = await Show([first, "warnings"], [second, "activity", third]);
            var primary = Find<Border>(editor, Primary);
            var extra = Find<Border>(editor, "compact.tray." + second);
            var last = Find<Border>(editor, "compact.tray." + third);
            Check(Ids(editor, "compact.tray.").SequenceEqual([Primary, "compact.tray." + second, "compact.tray." + third])
                && primary.Parent is StackPanel tray && tray.Orientation == Orientation.Horizontal
                && UIElementAutomationPeer.CreatePeerForElement(tray)!.GetName() == ui.Text("windows.taskbar")
                && tray.Children.OfType<Border>().All(icon => icon.Focusable && icon.Child is TaskbarIconFace && AutomationProperties.GetName(icon).Length > 0),
                "Both lanes contribute named, focusable buttons in quota order");
            Check(new[] { extra, last }.All(chip => chip.Opacity == .4 && Equals(chip.ToolTip, AutomationProperties.GetName(chip))
                && Descendants(chip).OfType<CompactQuotaGlyph>().Any()), "Faint placeholders draw their rings with name-only tooltips");
            Check(!editor.BeginPointer("activity", new Point()) && !editor.BeginPointer(second, new Point()),
                "Neither primary nor extra icons start a drag");
            void Click(Border icon)
            {
                foreach (var route in new[] { UIElement.MouseLeftButtonDownEvent, UIElement.MouseLeftButtonUpEvent })
                    icon.RaiseEvent(new MouseButtonEventArgs(Mouse.PrimaryDevice, Environment.TickCount, MouseButton.Left) { RoutedEvent = route });
            }
            Click(primary); Click(extra);
            PresentationInput.KeyDown(primary, Key.Enter); PresentationInput.KeyDown(extra, Key.Space);
            Check(selections.SequenceEqual(["activity", second, "activity", second]), "Clicks and keyboard activation select the same components even when idle");
            Check(Descendants(primary).OfType<CompactQuotaGlyph>().Any(), "The idle primary draws the first quota");
            Preview(layout, running);
            Check(Find<Border>(editor, Primary) == primary && Descendants(primary).OfType<ActivityBadge>().Any()
                && Find<Border>(editor, "compact.tray." + second) == extra, "Activity changes the face without replacing the buttons");

            foreach (var key in new[] { Key.Left, Key.Right, Key.Delete, Key.Back }) PresentationInput.KeyDown(primary, key);
            PresentationInput.KeyDown(last, Key.Right);
            Check(primary.ContextMenu == null && edits.Count == 0, "The primary has no edits and the last quota cannot move later");
            var menu = extra.ContextMenu ?? throw new InvalidOperationException("Missing extra quota context menu");
            Check(menu.Items.Cast<object>().Select(item => (item as MenuItem)?.Header).SequenceEqual(
                new object?[] { ui.Text("layout.earlier"), ui.Text("layout.later"), null, ui.Text("main.collapsed.remove") }),
                "Extra quotas offer earlier, later and remove");
            void Choose(int index) => ((MenuItem)menu.Items[index]).RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
            PresentationInput.KeyDown(extra, Key.Left); PresentationInput.KeyDown(extra, Key.Right);
            Choose(0); Choose(1); Choose(3);
            PresentationInput.KeyDown(extra, Key.Delete); PresentationInput.KeyDown(extra, Key.Back);
            var earlier = new CompactEdit("move", second, "leading", first);
            var later = new CompactEdit("move", second, "trailing");
            var remove = new CompactEdit("hide", second);
            Check(edits.SequenceEqual([earlier, later, earlier, later, remove, remove, remove]),
                "Keys and menu skip activity and warnings, cross lanes and hide the placeholder");
            var moved = await NativeCompactBar.Taskbar.ReadAsync(layout.Apply(new(), taskbar: true), ui.Language, ["codex"], snapshot.CompactContext, action: earlier);
            editor.SetSelected(second); Preview(moved, idle);
            Check(TaskbarLayout.Icons(moved.Settings)[0].ComponentId == second
                && Ids(editor, "compact.tray.").SequenceEqual([Primary, "compact.tray." + first, "compact.tray." + third])
                && Find<Border>(editor, Primary).Background is SolidColorBrush { Color.A: 77 },
                "Moving the second quota ahead of the first promotes it and its selection to the idle primary");

            CompactProjection MissingFirst(CompactProjection value) => value with
            {
                Components = value.Components.Select(item => item.Id == first ? item with { Visible = false }
                    : item.Id == "warnings" ? item with { Visible = true } : item).ToArray()
            };
            var missing = MissingFirst(layout);
            Preview(layout, idle);
            Preview(missing, idle);
            var faintFirst = Find<Border>(editor, "compact.tray." + first);
            Check(faintFirst.Opacity == .4 && Find<Border>(editor, Primary).Background is SolidColorBrush { Color.A: 77 }
                && !Ids(editor, "compact.tray.").Contains("compact.tray." + second),
                "When the leading reading disappears the next quota shares the primary chip and its selection");
            Preview(missing, running);
            Check(Find<Border>(editor, Primary).Background is SolidColorBrush { Color.A: 77 },
                "The idle quota stays mapped to the primary chip while tasks run");
            edits.Clear();
            PresentationInput.KeyDown(faintFirst, Key.Right);
            Check(edits.SequenceEqual([new CompactEdit("move", first, "trailing", "activity")]),
                "Even a placeholder at the start of the layout can move right");

            var separate = MissingFirst(await NativeCompactBar.Taskbar.ReadAsync(layout.Apply(new(), taskbar: true), ui.Language,
                ["codex"], snapshot.CompactContext, action: new("icons", Value: "separate")));
            editor.SetSelected(first);
            bool checkFocus = !PresentationInput.SkipForeground("TaskbarSettingsChecks.TrayFocus");
            if (checkFocus) { host.Activate(); faintFirst.Focus(); }
            Preview(separate, idle);
            var own = Find<Border>(editor, "compact.tray." + first);
            var badge = Find<Border>(editor, Primary);
            Check(own != faintFirst && own.Opacity == 1 && own.Background is SolidColorBrush { Color.A: 77 }
                && (!checkFocus || own.IsKeyboardFocused) && own.ContextMenu != null && badge.ContextMenu == null,
                "Separate Icons keeps focus and selection on the first quota and gives it a menu");
            CheckIdleBadge(badge, separate, idle, running);
            var firstIcon = TaskbarLayout.Icons(separate.Settings)[1];
            Check(TaskbarIconFace.Drawing(firstIcon, separate, idle, new(false, "multicolor"), 16).Quota?.Rings
                is [{ Dimmed: true, Remaining: null }], "A separate quota without a reading keeps a faint ring");
            edits.Clear();
            PresentationInput.KeyDown(own, Key.Right);
            PresentationInput.KeyDown(own, Key.Delete);
            PresentationInput.KeyDown(badge, Key.Delete);
            Check(edits.SequenceEqual([new CompactEdit("move", first, "trailing", "activity"), new CompactEdit("hide", first)]),
                "All separate quotas accept edits while the primary activity chip stays fixed");
            Preview(separate, running with { Ending = "checkmark.circle" });
            Check(Descendants(badge).OfType<ActivityBadge>().Single().HasEndingMarker,
                "The warning dot leaves the activity ending mark in place");
            editor.SetSelected("warnings");
            Check(badge.Background is SolidColorBrush { Color.A: 77 }, "Warnings use the first separate chip");

            edits.Clear();
            var quotas = await Show([first, second], [third, "warnings"]);
            PresentationInput.KeyDown(Find<Border>(editor, "compact.tray." + second), Key.Right);
            Check(edits.SequenceEqual([new CompactEdit("move", second, "trailing", "warnings")]),
                "A later move across lanes lands just after the next quota and before the following warning");
            bool Highlighted() => Find<Border>(editor, Primary).Background is SolidColorBrush { Color.A: 77 };
            editor.SetSelected("activity");
            Check(!Highlighted(), "Activity that is not on the taskbar leaves the primary icon unhighlighted");
            editor.SetSelected("warnings");
            Check(Highlighted(), "Warnings on the taskbar highlight the primary icon");
            var unreadable = quotas with { Components = quotas.Components.Select(item => item with { Visible = item.Id == "warnings" }).ToArray() };
            Preview(unreadable, idle);
            editor.SetSelected(first);
            Check(Highlighted() && Descendants(Find<Border>(editor, Primary)).OfType<Image>().Any()
                && Ids(editor, "compact.tray.").SequenceEqual([Primary, "compact.tray." + second, "compact.tray." + third]),
                "With no visible quota the first quota stays on the logo chip and the rest remain placeholders");
            var onlyQuotas = await Show([first], [second]);
            Preview(await NativeCompactBar.Taskbar.ReadAsync(onlyQuotas.Apply(new(), taskbar: true), ui.Language, ["codex"],
                snapshot.CompactContext, action: new("icons", Value: "separate")), idle);
            editor.SetSelected("warnings");
            Check(!Highlighted() && Find<Border>(editor, Primary).ContextMenu == null, "Unplaced warnings do not highlight the primary quota");
            editor.SetSelected(first);
            Check(Highlighted(), "Without activity the first separate quota owns the primary chip");
        }
        finally { host.Close(); }
    }

    private static void CheckPreview(CompactLayoutEditorView editor, CompactProjection projection, EngineHeader header)
    {
        bool warning = projection.Components.Any(item => item.Id == "warnings" && item.Visible);
        var icons = TaskbarLayout.Icons(projection.Settings, header, warning, projection.VisibleQuotaIds);
        var chips = ((StackPanel)Find<Border>(editor, Primary).Parent).Children.OfType<Border>().ToArray();
        Check(chips.Take(icons.Length).All(chip => chip.Opacity == 1) && chips.Skip(icons.Length).All(chip => chip.Opacity == .4)
            && (projection.Settings?.SeparateIcons != true || chips.Length == icons.Length),
            "Only real tray icons appear at full opacity before any placeholders");
        for (int index = 0; index < icons.Length; index++)
        {
            var icon = icons[index];
            var face = (TaskbarIconFace)chips[index].Child;
            var visual = ((Viewbox)face.Children[0]).Child;
            Check(AutomationProperties.GetAutomationId(chips[index]) == (index == 0 ? Primary : "compact.tray." + icon.ComponentId)
                && (icon.Face switch { TaskbarFaceKind.Activity => visual is ActivityBadge, TaskbarFaceKind.Quota => visual is CompactQuotaGlyph,
                    _ => visual is Image }), "Each preview chip matches the tray's order and face");
            var dot = face.Children.OfType<Ellipse>().SingleOrDefault();
            Check(icon.WarningDot ? dot is { HorizontalAlignment: HorizontalAlignment.Left, VerticalAlignment: VerticalAlignment.Top }
                && dot.Width == face.Width * .34 && dot.Stroke != null && dot.StrokeThickness == face.Width / 16 : dot == null,
                "The tray warning keeps its rim and sits at the top left of the first icon");
        }
    }

    private static void CheckIdleBadge(Border chip, CompactProjection projection, EngineHeader idle, EngineHeader running)
    {
        var badge = Descendants(chip).OfType<ActivityBadge>().Single();
        var ink = badge.Taskbar!;
        static Border Track(ActivityBadge value) => value.Children.OfType<Border>().Single(border => border.CornerRadius == new CornerRadius(10));
        var track = Track(badge);
        var island = new ActivityBadge(); island.Update(idle, false);
        Check(badge.RingMode == "idle" && track.Visibility == Visibility.Visible && track.BorderBrush == ink.Neutral && track.Opacity == .22
            && track.BorderThickness == new Thickness(2) && Descendants(badge).OfType<Ellipse>().Any(dot => dot.Width == 5 && dot.Fill == ink.Neutral)
            && Track(island).Visibility == Visibility.Collapsed, "Only the tray draws a faint neutral ring around the idle dot");
        var icon = TaskbarLayout.Icons(projection.Settings)[0];
        object Signature(EngineHeader? header) => TaskbarIconFace.Drawing(icon, projection, header, ink, 16).Signature;
        EngineHeader?[] others = [null, running, idle with { Attention = "approval" }, idle with { Ending = "checkmark.circle" }];
        Check(others.All(header => !Equals(Signature(idle), Signature(header))), "The idle tray bitmap differs from startup and every busy state");
    }

    private static IEnumerable<string> Ids(DependencyObject root, string prefix) => Descendants(root).OfType<FrameworkElement>()
        .Select(AutomationProperties.GetAutomationId).Where(id => id.StartsWith(prefix, StringComparison.Ordinal));
    private static void InvokeIcon(Border icon) =>
        ((IInvokeProvider)UIElementAutomationPeer.CreatePeerForElement(icon)!.GetPattern(PatternInterface.Invoke)!).Invoke();

    private static Task Wait(Func<bool> condition, string message) => PresentationWait.UntilAsync(condition, message);
    private static T? FindOrNull<T>(DependencyObject root, string id) where T : FrameworkElement =>
        Descendants(root).OfType<T>().SingleOrDefault(value => AutomationProperties.GetAutomationId(value) == id);
    private static T Find<T>(DependencyObject root, string id) where T : FrameworkElement =>
        FindOrNull<T>(root, id) ?? throw new InvalidOperationException("Missing control " + id);
    private static void Invoke(Button value) => ((IInvokeProvider)new ButtonAutomationPeer(value).GetPattern(PatternInterface.Invoke)).Invoke();
    private static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
    private sealed class RegistryFixture : ITrayIconPromotionSource, IDisposable
    {
        private TrayIconRegistryEntry[] entries = [];
        internal Action? Signal;
        internal void Set(int promoted, uint uid = TaskbarLayout.PrimaryUid) { entries = [new(Environment.ProcessPath!, uid, promoted)]; Signal!(); }
        public IReadOnlyList<TrayIconRegistryEntry> Read() => entries;
        public IDisposable Watch(Action read) { Signal = read; return this; }
        public void Dispose() => Signal = null;
    }
    private sealed class Startup : IStartupRegistration
    {
        public StartupRegistrationState Read() => new(false, true);
        public bool Set(bool enabled) => true;
    }
}
