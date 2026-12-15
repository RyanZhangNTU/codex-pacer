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
        const string island = """{ "version":1, "leading":["tps"], "trailing":[], "quotas":{}, "warnings":["ssh"] }""";
        var savedPlace = new IslandPlacement(IslandEdge.Left, 0, .6);
        var starting = new DesktopPreferences { LastSettingsPane = "position", SettingsLayoutTab = "expandedPanel", DisplayMode = "floating",
            IslandPlacement = savedPlace, IslandHideMode = "idle", IslandExpandMode = "click", CompactBarConfiguration = island, WarningKinds = ["ssh"] };
        await using var engine = new EngineClient();
        await engine.StartAsync(Path.Combine(AppContext.BaseDirectory, "Engine/PacerEngine.exe"), true, language, referenceFixture: true, demoCodexWindows: true);
        await Wait(() => engine.LatestSnapshot?.CompactContext != null, "The reference fixture publishes compact context");
        await CheckDefaultLayouts(engine, language);
        var session = new PreferencesSession(starting, _ => Task.CompletedTask, _ => true, p => PreferencesAcknowledgement.ValidateAsync(engine, p));
        var ui = UiText.For(language == "zh-Hans");
        var registry = new RegistryFixture();
        var window = new SettingsWindow(ui, session, new Startup(), true, dark, engine, taskbarPromotionSource: registry) { IsHitTestVisible = false, ShowActivated = false };
        try
        {
            await CheckTrayEdits(ui, window.Resources, engine.LatestSnapshot!);
            window.Show(); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            var search = Find<TextBox>(window, "settings.search");
            foreach (string key in new[] { "layout.icons", "layout.icons.single", "layout.icons.separate", "windows.taskbar" })
            {
                search.Text = ui.Text(key);
                var matches = window.SearchMatches();
                Check(matches.Contains("collapsedBar") && (key != "windows.taskbar" || matches.Contains("position")),
                    "Settings search finds the Taskbar pages for " + search.Text);
            }
            search.Clear();
            var cards = Descendants(window).OfType<RadioButton>().Where(card => card.GroupName == "settings.position.modes").ToArray();
            Check(cards.Select(AutomationProperties.GetAutomationId).SequenceEqual(["settings.position.island", "settings.position.free", "settings.position.taskbar"]),
                "Position presents Island, Free Move and Taskbar in order");
            var taskbar = cards[2];
            var display = Find<ComboBox>(window, "settings.position.display");
            var memory = Find<CheckBox>(window, "settings.position.memory");
            var reset = Find<Button>(window, "settings.position.reset");
            var fullscreen = Find<CheckBox>(window, "settings.position.fullscreen");
            var detail = Descendants(window).OfType<TextBlock>().Single(text => text.Text == ui.Text("menu_bar.fullscreen_detail"));
            double Top(FrameworkElement control) => control.TranslatePoint(new Point(), window).Y;
            Button LayoutLink(string labelKey)
            {
                window.UpdateLayout();
                var button = Find<Button>(window, "settings.position.layout_link");
                Check(button.IsVisible && Equals(button.Content, ui.Text("menu_bar.open_layout"))
                    && button.Foreground is SolidColorBrush ink && ink.Color == ((SolidColorBrush)window.Resources["SettingsAccentText"]).Color
                    && button.Parent is Grid row && row.Children.OfType<TextBlock>().Single() is { IsVisible: true } label && label.Text == ui.Text(labelKey)
                    && Top(button) < Top(Find<CheckBox>(window, "settings.position.fullscreen")),
                    "Position labels the Layout link above Full Screen for " + labelKey);
                return button;
            }
            var link = LayoutLink("layout.collapsed_link");
            var hint = Find<TaskbarPromotionHint>(window, "settings.position.taskbar_hidden");
            Check(cards[1].IsChecked == true && display.IsVisible && memory.IsVisible && reset.IsVisible && fullscreen.IsVisible
                && !detail.IsVisible && Top(link) < Top(reset) && Top(reset) < Top(memory) && registry.Signal == null,
                "Free Move puts the link under the choices, then the position controls, without a fullscreen subtitle or registry watcher");
            Check(Descendants(taskbar).OfType<TaskbarIconFace>().ToArray() is [{ Badge.CoreText: "2" }, { Badge: null }]
                && Descendants(taskbar).OfType<CompactQuotaGlyph>().Any(glyph => glyph.Taskbar != null && glyph.RingCount == 1),
                "The Taskbar choice illustrates the default activity and quota icons");
            var subtitle = Find<TextBlock>(window, "settings.subtitle");
            var collapse = Find<Border>(window, "settings.position.collapseExpand");
            var preview = Find<CollapseExpandPreview>(window, "settings.position.preview");
            Check(subtitle.Text == ui.Text("windows.position_subtitle") && collapse.IsVisible && preview.IsVisible
                && Top(fullscreen) < Top(collapse) && Top(collapse) < Top(preview), "Free Move shows the island controls and preview below the position choices");
            Select(taskbar);
            await Wait(() => session.Current.TaskbarMode && link.IsEnabled, "Selecting Taskbar saves the mode");
            Check(taskbar.IsChecked == true && !display.IsVisible && !memory.IsVisible && !reset.IsVisible && fullscreen.IsVisible && detail.IsVisible
                && LayoutLink("windows.taskbar_link") == link,
                "Taskbar updates the same link, hides the position rows and explains fullscreen alerts");
            Check(taskbar == Find<RadioButton>(window, "settings.position.taskbar") && subtitle.Text == ui.Text("windows.position_subtitle")
                && !collapse.IsVisible && !preview.IsVisible && !preview.Running,
                "Switching to Taskbar hides the island section in place and stops the preview");
            Check(session.Current.DisplayMode == "floating" && session.Current.IslandPlacement == savedPlace
                && session.Current.IslandHideMode == "idle" && session.Current.IslandExpandMode == "click", "Entering Taskbar preserves the island preferences");
            registry.Set(0);
            await Wait(() => hint.IsVisible, "A hidden notification-area icon shows the promotion hint");
            window.UpdateLayout();
            Check(Top(taskbar) < Top(hint) && Top(hint) < Top(link) && Top(link) < Top(fullscreen),
                "The hidden-icon hint comes between the mode cards and the link, with fullscreen last");
            Check(Find<Button>(window, "settings.position.taskbar_settings").IsVisible, "The hint includes the taskbar settings button");
            registry.Set(1);
            await Wait(() => !hint.IsVisible, "Promoting the icon removes the hint immediately");

            Invoke(link);
            try
            {
                await Wait(() => session.Current.LastSettingsPane == "layout" && session.Current.SelectedLayoutTab == "collapsedBar"
                    && FindOrNull<Button>(window, "compact.restore")?.IsEnabled == true
                    && Descendants(window).OfType<CompactLayoutEditorView>().Any(view => view.IsEnabled),
                    "The link opens the Taskbar editor with its fresh projection");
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
            CheckLibrary(window, ui, single: false);
            bool Shows(string key) => Descendants(window).OfType<TextBlock>().Any(text => text.IsVisible && text.Text == ui.Text(key));
            Check(Shows("windows.taskbar_layout_hint") && !Shows("main.collapsed.subtitle")
                && ui.Text("windows.taskbar_layout_hint") == (language == "zh-Hans" ? "点图标查看设置。" : "Click an icon to see its settings."),
                "The hint only explains how to inspect an icon");
            await session.WaitForChangesAsync();
            Check(session.Current.TaskbarConfiguration == null, "Opening the Taskbar editor leaves its default unsaved");
            var initial = engine.LatestSnapshot!;
            var before = (await NativeCompactBar.Taskbar.ReadAsync(session.Current, language,
                NativeCompactBar.Providers(session.Current, initial), initial.CompactContext)).Settings!;
            string[] rowIds = before.Leading.Concat(before.Trailing).ToArray();
            Check(before.Quotas.Count == 1 && rowIds.SequenceEqual(new[] { "activity" }.Concat(before.Quotas.Keys).Append("warnings")),
                "The editor starts from the filtered Core defaults");
            var editor = Descendants(window).OfType<CompactLayoutEditorView>().Single();
            var single = Find<RadioButton>(window, "compact.icons.single");
            var separate = Find<RadioButton>(window, "compact.icons.separate");
            var footer = Descendants(window).OfType<TextBlock>().Single(text => text.Text == ui.Text("windows.taskbar_icons_separate_detail"));
            Check(before.SeparateIcons && Shows("layout.icons") && single.IsVisible && single.IsChecked == false
                && separate.IsVisible && separate.IsChecked == true && Equals(single.Content, ui.Text("layout.icons.single"))
                && Equals(separate.Content, ui.Text("layout.icons.separate")) && Top(single) < Top(footer) && Top(footer) < Top(editor),
                "An unsaved layout starts at Separate Icons with its explanation");
            Check(FindOrNull<FrameworkElement>(editor, "compact.taskbar.row") == null && !Ids(editor, "compact.chip.").Any()
                && !Ids(editor, "compact.lane.").Any() && Ids(editor, "compact.tray.").SequenceEqual([Primary, "compact.tray." + before.Quotas.Keys.Single()]),
                "Activity and quota start with separate icons without a pill, chips or lanes");
            var faces = Descendants(editor).OfType<TaskbarIconFace>().ToArray();
            Check(faces.Length == 2 && faces.All(face => face.Width == 2 * TaskbarIconFace.LogicalSize),
                "The preview draws both icons at twice tray size");
            var tile = Find<Button>(window, "compact.component.quotaComponent");
            var add = Find<Button>(window, "compact.component.quotaComponent.toggle");
            var title = Find<TextBlock>(window, "compact.inspector.title");
            string QuotaTitle(int index) => ui.Text("layout.quota_component.numbered").Replace("%ld", index.ToString());
            CompactBarSettings Saved() => CompactBarSettings.Read(session.Current.TaskbarConfiguration)!;
            bool Selected(Border icon) => icon.BorderBrush is SolidColorBrush border && border.Color == ((SolidColorBrush)window.Resources["SettingsAccent"]).Color
                && icon.Background is SolidColorBrush { Color.A: 77 };
            async Task SwitchIcons(bool one)
            {
                var choice = one ? single : separate;
                var saved = session.Current.TaskbarConfiguration == null ? before : Saved();
                var ids = saved.Leading.Concat(saved.Trailing).Where(saved.Quotas.ContainsKey).ToArray();
                Select(choice);
                await Wait(() => session.Current.TaskbarConfiguration != null && Saved().Icons == (one ? "single" : "separate") && editor.IsEnabled && choice.IsChecked == true
                    && footer.Text == ui.Text(one ? "layout.icons.single_detail" : "windows.taskbar_icons_separate_detail"),
                    "The icon choice saves and updates the footer and preview");
                var current = Saved();
                Check(current.Leading.SequenceEqual(saved.Leading) && current.Trailing.SequenceEqual(saved.Trailing)
                    && ids.All(id => current.Quotas[id] == saved.Quotas[id]) && session.Current.CompactBarConfiguration == island,
                    "Switching icons preserves every quota, both lanes and the island layout");
                CheckLibrary(window, ui, single: one);
                string? tileName = tile.Content is Grid tileRow ? tileRow.Children.OfType<TextBlock>().First().Text : null;
                Check(add.IsEnabled && Equals(add.Tag, one ? "added" : "add")
                    && tileName ==(one ? ui.Text("layout.quota_component") : ui.Text("layout.quota_component") + "  " + ids.Length)
                    && (one || AutomationProperties.GetItemStatus(tile) == ids.Length.ToString())
                    && Ids(editor, "compact.tray.").SequenceEqual(one ? [Primary] : ids.Select(id => "compact.tray." + id).Prepend(Primary)),
                    "One Icon checks its one quota like the other tiles; Separate Icons restores the count, every quota and the add button");
            }
            void CheckWarnings(bool options)
            {
                Check((!session.Current.TaskbarMode || Selected(Find<Border>(editor, Primary))) && Find<Button>(window, "compact.warnings.choose").IsVisible
                    && Find<Border>(window, "compact.option.warningStyle").IsVisible == options
                    && Find<Border>(window, "compact.option.warningLimit").IsVisible == options
                    && Shows("layout.option.warning_style") == options && Shows("layout.option.warning_limit") == options,
                    "The warning link stays available and only the island offers style and limit");
            }

            await SwitchIcons(one: true);
            var primary = Find<Border>(editor, Primary);
            Check(Descendants(editor).OfType<TaskbarIconFace>().Single().Width == 2 * TaskbarIconFace.LogicalSize,
                "One Icon keeps the shared primary icon at twice tray size");
            Check(add.IsEnabled && Equals(add.Tag, "added"), "One Icon shows its placed quota with a check, like activity and warnings");
            InvokeIcon(primary);
            await Wait(() => Find<ComboBox>(window, "compact.singleTask").IsVisible && Selected(primary), "The primary icon selects activity");
            Check(Find<ComboBox>(window, "compact.multiRing").IsVisible && Find<RadioButton>(window, "compact.option.multiCore.count").IsVisible
                && Find<RadioButton>(window, "compact.option.endMark.on").IsVisible, "All four activity choices remain available");
            Invoke(tile);
            await Wait(() => FindOrNull<RadioButton>(window, "compact.quota.track.one")?.IsVisible == true && Selected(primary),
                "The quota tile selects the idle quota on the primary icon");
            Check(!Ids(window, "compact.quota.show.").Any() && !Ids(window, "compact.quota.number.").Any()
                && !Ids(window, "compact.quota.numberFrom.").Any() && !Shows("layout.quota_component.dim_ring") && !Shows("layout.quota_component.dim_arc"),
                "The Taskbar quota inspector keeps tracking choices and omits Show, numbers and the alternate hint");
            Invoke(Find<Button>(window, "compact.inspector.toggle"));
            await Wait(() => session.Current.TaskbarConfiguration != null && Saved().Quotas.Count == 0 && editor.IsEnabled && add.IsEnabled && Equals(add.Tag, "add")
                && Find<ComboBox>(window, "compact.singleTask").IsVisible, "Removing the only quota selects activity and shows the plus");
            var activityToggle = Find<Button>(window, "compact.component.activity.toggle");
            Invoke(activityToggle);
            await Wait(() => editor.IsEnabled && Equals(activityToggle.Tag, "add"), "The layout now contains only warnings");
            window.SelectCompactComponent(before.Quotas.Keys.Single());
            CheckWarnings(options: false);
            Invoke(activityToggle);
            await Wait(() => editor.IsEnabled && Equals(activityToggle.Tag, "added"), "Activity can return without a quota");
            Invoke(add);
            await Wait(() => Saved().Quotas.Count == 1 && editor.IsEnabled && Equals(add.Tag, "added")
                && Find<RadioButton>(window, "compact.quota.track.one").IsVisible, "One Icon adds and selects one quota, then shows its check");

            var scroller = Find<ScrollViewer>(window, "settings.content");
            window.Height = window.MinHeight;
            scroller.ScrollToVerticalOffset(16);
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            double offset = scroller.VerticalOffset;
            await SwitchIcons(one: false);
            Check(offset > 0 && scroller.VerticalOffset == offset && Selected(Find<Border>(editor, "compact.tray." + Saved().Quotas.Keys.Single())),
                "The quota selection and scroll offset survive the switch to Separate Icons");
            Invoke(add);
            await Wait(() => Saved().Quotas.Count == 2 && editor.IsEnabled && Descendants(editor).OfType<TaskbarIconFace>().Count() == 3,
                "Adding another quota gives it a separate icon");
            string? separateJson = session.Current.TaskbarConfiguration;
            var after = Saved();
            string[] quotas = after.Leading.Concat(after.Trailing).Where(after.Quotas.ContainsKey).ToArray();
            var own = Find<Border>(editor, "compact.tray." + quotas[0]);
            var extra = Find<Border>(editor, "compact.tray." + quotas[1]);
            var badge = Find<Border>(editor, Primary);
            Check(own.ContextMenu != null && extra.ContextMenu != null && badge.ContextMenu == null && own.Opacity == 1 && extra.Opacity == 1
                && Equals(extra.ToolTip, QuotaTitle(2)) && AutomationProperties.GetName(extra) == QuotaTitle(2),
                "Separate quota icons have their own names and menus");
            InvokeIcon(badge);
            await Wait(() => Selected(badge) && Find<ComboBox>(window, "compact.singleTask").IsVisible, "Activity selects its own icon");
            InvokeIcon(own);
            await Wait(() => title.Text == QuotaTitle(1) && Selected(own) && !Selected(badge), "The first separate quota opens its inspector");
            InvokeIcon(extra);
            await Wait(() => title.Text == QuotaTitle(2) && Selected(extra) && !Selected(badge), "The extra icon selects its own quota");
            Invoke(tile);
            await Wait(() => title.Text == QuotaTitle(1) && Selected(own) && !Selected(extra), "Separate Icons cycles back to the first quota");
            Invoke(tile);
            await Wait(() => title.Text == QuotaTitle(2) && Selected(extra), "Separate Icons cycles to the next quota");
            await SwitchIcons(one: true);
            primary = Find<Border>(editor, Primary);
            await Wait(() => title.Text == ui.Text("layout.quota_component") && window.CompactSelected == quotas[0] && Selected(primary),
                "A selected extra quota falls back to the shown quota");
            Invoke(Find<Button>(window, "compact.component.warnings"));
            await Wait(() => Find<Button>(window, "compact.warnings.choose").IsVisible, "Warnings open their inspector");
            CheckWarnings(options: false);
            await SwitchIcons(one: false);
            CheckWarnings(options: false);
            await SwitchIcons(one: true);
            CheckWarnings(options: false);
            Invoke(tile);
            string shownQuota = Saved().Leading.Concat(Saved().Trailing).First(Saved().Quotas.ContainsKey);
            await Wait(() => title.Text == ui.Text("layout.quota_component") && window.CompactSelected == shownQuota
                && Selected(Find<Border>(editor, Primary)), "The quota tile selects the shown quota under an unnumbered title");
            Invoke(tile);
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(title.Text == ui.Text("layout.quota_component") && window.CompactSelected == shownQuota,
                "Repeated clicks in One Icon never cycle to the extra quota");

            // Saved number-only quotas still need rings in the tray.
            var snapshot = engine.LatestSnapshot!;
            var providers = NativeCompactBar.Providers(session.Current, snapshot);
            var legacy = await NativeCompactBar.Taskbar.ReadAsync(session.Current, language, providers, snapshot.CompactContext,
                action: new("quota", quotas[0], Field: "show", Value: "numberOnly"));
            var projected = await NativeCompactBar.Taskbar.ReadAsync(legacy.Apply(session.Current, taskbar: true), language, providers, snapshot.CompactContext);
            Check(projected.Settings!.Quotas[quotas[0]].Show == "numberOnly" && projected.Components.Single(component => component.Id == quotas[0]).Quota?.Rings.Length == 0
                && projected.TaskbarRingComponents?.Single(component => component.Id == quotas[0]).Quota?.Rings.Length > 0
                && session.Current.CompactBarConfiguration == island, "Tray faces receive rings for number-only quotas without changing either saved layout");

            string disabled = projected.QuotaServices.First(service => !service.Enabled).Provider;
            Find<ComboBox>(window, "compact.quota.service.0").SelectedValue = disabled;
            // One Icon names its only quota without a number.
            bool ShowsQuota(string id) => title.Text == ui.Text("layout.quota_component") && window.CompactSelected == id;
            await Wait(() => Saved().Quotas[quotas[0]].First.Provider == disabled && editor.IsEnabled && ShowsQuota(quotas[1])
                && Selected(Find<Border>(editor, Primary)), "When the first quota loses its reading the inspector follows the second");
            window.SelectCompactComponent(quotas[0]);
            Check(ShowsQuota(quotas[1]) && Selected(Find<Border>(editor, Primary)), "A hidden first quota cannot be selected directly");
            InvokeIcon(Find<Border>(editor, Primary));
            await Wait(() => Find<ComboBox>(window, "compact.singleTask").IsVisible, "The primary still selects activity");
            Invoke(tile);
            await Wait(() => ShowsQuota(quotas[1]), "The tile skips the first quota when only the second is visible");
            Invoke(tile);
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(ShowsQuota(quotas[1]) && Equals(add.Tag, "added"), "The tile stays on the second quota while the first is hidden");
            Find<ComboBox>(window, "compact.quota.service.0").SelectedValue = disabled;
            await Wait(() => Saved().Quotas[quotas[1]].First.Provider == disabled && editor.IsEnabled && ShowsQuota(quotas[0])
                && Selected(Find<Border>(editor, Primary)) && Equals(add.Tag, "added"), "With no readings the first placed quota stays editable");
            Invoke(add);
            await Wait(() => Saved().Quotas.Keys.SequenceEqual([quotas[1]]) && editor.IsEnabled && ShowsQuota(quotas[1]) && Equals(add.Tag, "added"),
                "The check removes the quota the icon shows, and the next saved quota takes its place");

            window.SelectCompactComponent("warnings");
            Invoke(Find<Button>(window, "compact.warnings.choose"));
            await Wait(() => FindOrNull<CheckBox>(window, "settings.reminders.fiveHour") is { IsVisible: true, IsEnabled: true },
                "The warning link opens Alerts & Notifications with the Taskbar projection");
            Check(Find<CheckBox>(window, "settings.reminders.popups").IsVisible && Find<ComboBox>(window, "settings.reminders.retention").IsVisible,
                "Taskbar keeps pop-ups and retention in Alerts & Notifications");
            var fiveHour = Find<CheckBox>(window, "settings.reminders.fiveHour");
            Check(fiveHour.IsChecked == true && Find<CheckBox>(window, "settings.reminders.ssh").IsChecked == true,
                "Alerts & Notifications shows the Taskbar kinds even with warnings off the island");
            void ToggleWarning() => ((IToggleProvider)new CheckBoxAutomationPeer(fiveHour).GetPattern(PatternInterface.Toggle)).Toggle();
            ToggleWarning();
            await Wait(() => !Saved().Warnings.Contains("fiveHour") && fiveHour.IsEnabled && fiveHour.IsChecked == false,
                "Turning off a kind removes it from the Taskbar configuration");
            Check(session.Current.CompactBarConfiguration == island && session.Current.WarningKinds.SequenceEqual(["ssh"]) && Saved().Warnings.Contains("ssh"),
                "Changing a Taskbar warning preserves the island and other kinds");
            ToggleWarning();
            await Wait(() => Saved().Warnings.Contains("fiveHour") && fiveHour.IsEnabled && fiveHour.IsChecked == true,
                "Turning a kind back on restores it to the Taskbar");
            Check(session.Current.CompactBarConfiguration == island && session.Current.WarningKinds.SequenceEqual(["ssh"]),
                "Enabling a Taskbar warning leaves the island's warnings component off");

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
            var hide = Find<RadioButton>(window, "settings.position.hide.idle");
            var expand = Find<RadioButton>(window, "settings.position.expand.click");
            Check(!hide.IsVisible && !expand.IsVisible && !Shows("show_expand.collapse_expand")
                && !Find<Border>(window, "settings.position.collapseExpand").IsVisible && subtitle.Text == ui.Text("windows.position_subtitle")
                && !Descendants(window).OfType<CollapseExpandPreview>().Any(), "Opening Position & Expand in Taskbar omits the island section and its preview");

            string? taskbarLayout = session.Current.TaskbarConfiguration;
            foreach (var (mode, displayMode) in new[] { ("free", "floating"), ("island", "notch") })
            {
                await window.NavigateAsync("position", "expandedPanel");
                var choice = Find<RadioButton>(window, "settings.position." + mode);
                Select(choice);
                await Wait(() => !session.Current.TaskbarMode && session.Current.DisplayMode == displayMode && choice.IsEnabled,
                    "Position saves " + mode);
                Check(choice == Find<RadioButton>(window, "settings.position." + mode)
                    && Find<Border>(window, "settings.position.collapseExpand").IsVisible && Find<CollapseExpandPreview>(window, "settings.position.preview").IsVisible
                    && (mode != "free" || hide.IsVisible && expand.IsVisible && hide.IsChecked == true && expand.IsChecked == true),
                    "Returning to " + mode + " reveals the island controls and preview without replacing the mode choice");
                var islandLink = LayoutLink("layout.collapsed_link");
                Check(!Shows("menu_bar.fullscreen_detail") && Top(choice) < Top(islandLink)
                    && Top(islandLink) < Top(Find<ComboBox>(window, "settings.position.display")),
                    "The island layout link sits under the choices, above the display controls, without a fullscreen subtitle");
                Invoke(islandLink);
                await Wait(() => session.Current.LastSettingsPane == "layout" && session.Current.SelectedLayoutTab == "collapsedBar"
                    && FindOrNull<StackPanel>(window, "compact.lane.leading")?.IsVisible == true,
                    "The " + mode + " link opens the island editor even when Expanded Panel was saved");
            }
            Check(Equals(Find<RadioButton>(window, "settings.layout.tab.collapsedBar").Content, ui.Text("settings.pane.collapsed"))
                && Find<TextBlock>(window, "settings.subtitle").Text == ui.Text("layout.subtitle")
                && session.Current.TaskbarConfiguration == taskbarLayout, "Leaving Taskbar restores the collapsed-bar tab and keeps the Taskbar layout");
            Check(Find<StackPanel>(window, "compact.lane.leading") != Find<StackPanel>(window, "compact.lane.trailing")
                && FindOrNull<StackPanel>(window, "compact.taskbar.row") == null && !Ids(window, "compact.tray.").Any()
                && !Ids(window, "compact.icons").Any() && !Shows("layout.icons.single_detail") && !Shows("windows.taskbar_icons_separate_detail")
                && Shows("main.collapsed.subtitle") && Descendants(window).OfType<TextBlock>().Any(text => AutomationProperties.GetHeadingLevel(text) == AutomationHeadingLevel.Level3),
                "The island editor keeps two lanes, the drag hint and library headings");
            await Wait(() => Find<Button>(window, "compact.component.quotaComponent.toggle").IsEnabled, "The island can add a quota");
            window.SelectCompactComponent("warnings");
            CheckWarnings(options: true);
            Invoke(Find<Button>(window, "compact.component.quotaComponent.toggle"));
            await Wait(() => FindOrNull<RadioButton>(window, "compact.quota.show.numberOnly") is { IsEnabled: true, IsVisible: true },
                "The island quota inspector offers its Show choices");
            var numberOnly = Find<RadioButton>(window, "compact.quota.show.numberOnly");
            Select(numberOnly);
            await Wait(() => CompactBarSettings.Read(session.Current.CompactBarConfiguration)?.Quotas.Values.Single().Show == "numberOnly"
                && session.Current.TaskbarConfiguration == taskbarLayout, "The island saves Number without changing the Taskbar layout");
        }
        finally { window.AllowClose = true; window.Close(); }
    }

    private static async Task CheckDefaultLayouts(EngineClient engine, string language)
    {
        var context = engine.LatestSnapshot!.CompactContext;
        foreach (bool taskbar in new[] { false, true })
        {
            var bar = taskbar ? NativeCompactBar.Taskbar : NativeCompactBar.Shared;
            var session = new PreferencesSession(new() { TaskbarMode = taskbar }, _ => Task.CompletedTask, _ => true,
                p => PreferencesAcknowledgement.ValidateAsync(engine, p));
            await bar.ReadAsync(session.Current, language, [], context);
            var empty = bar.Read(session.Current, language, [], context, session: session);
            await session.WaitForChangesAsync();
            Check(empty.Settings is { Quotas.Count: 0 } none && (!taskbar || none.SeparateIcons && none.Leading.Concat(none.Trailing).SequenceEqual(["activity", "warnings"]))
                && session.Current is { CompactBarConfiguration: null, TaskbarConfiguration: null },
                "With no service on, the default stays unsaved and the taskbar has only activity and warnings");
            Check(await session.ChangeAsync(p => p with { LastSettingsPane = "layout" }) == PreferencesApplyResult.Applied
                && PreferencesCodec.Decode(PreferencesCodec.Encode(session.Current)) is { CompactBarConfiguration: null, TaskbarConfiguration: null, HasLegacyCompactSettings: false },
                "An unrelated edit after the first snapshot leaves both defaults automatic across launches");
            var enabled = await bar.ReadAsync(session.Current, language, ["codex"], context);
            Check(enabled.Settings!.Quotas.Values.Single().First.Provider == "codex"
                && (!taskbar || TaskbarLayout.Icons(enabled.Settings).Length == 2), "A newly enabled service gets its own quota icon");
        }
        var legacy = PreferencesCodec.Decode("""{"schemaVersion":2,"compactSingleTask":"count"}"""u8);
        var acknowledged = await PreferencesAcknowledgement.ValidateAsync(engine, legacy with { LastSettingsPane = "layout" });
        Check(CompactBarSettings.Read(acknowledged.CompactBarConfiguration)?.SingleTask == "count" && acknowledged.TaskbarConfiguration == null,
            "An unrelated edit still adopts Core's import of a 4.10.0 profile");
    }

    private static void CheckLibrary(SettingsWindow window, UiText ui, bool single)
    {
        string[] headings = ["layout.icons.when_busy", "layout.icons.when_idle", "layout.icons.when_warning"];
        string[] tiles = ["compact.component.activity", "compact.component.quotaComponent", "compact.component.warnings"];
        var buttons = Ids(window, "compact.component.").ToArray();
        Check(buttons.Length == 6 && buttons.ToHashSet().SetEquals(tiles.Concat(tiles.Select(id => id + ".toggle"))),
            "The taskbar library contains only activity, quota and warnings with one toggle each");
        var grid = Descendants(window).OfType<UniformGrid>().Single(panel => FindOrNull<Button>(panel, tiles[0]) != null);
        var groups = (StackPanel)grid.Parent;
        if (!single)
        {
            Check(groups.Children.Count == 1 && grid.Columns == 2 && grid.Children.Count == 3
                && !Descendants(groups).OfType<TextBlock>().Any(text => AutomationProperties.GetHeadingLevel(text) == AutomationHeadingLevel.Level3),
                "Separate Icons uses a flat two-column grid without headings");
            return;
        }
        Check(groups.Children.Count == 6, "One Icon has three headings and three grids");
        for (int i = 0; i < headings.Length; i++)
        {
            Check(groups.Children[2 * i] is TextBlock { IsVisible: true, FontSize: 11.5 } heading && heading.Text == ui.Text(headings[i])
                && AutomationProperties.GetHeadingLevel(heading) == AutomationHeadingLevel.Level3
                && groups.Children[2 * i + 1] is UniformGrid { Columns: 1, Children.Count: 1 } row
                && FindOrNull<Button>(row, tiles[i]) is { IsVisible: true } tile && tile.ActualWidth > groups.ActualWidth * 0.9,
                headings[i] + " groups just " + tiles[i] + " across the whole row");
        }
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
            CheckTrayFrame(layout, snapshot, running);
            var primary = Find<Border>(editor, Primary);
            Check(Ids(editor, "compact.tray.").SequenceEqual([Primary]) && primary.Focusable && primary.ContextMenu == null
                && Descendants(primary).OfType<CompactQuotaGlyph>().Any(), "One Icon draws only the idle quota for both lanes");
            void Click(Border icon)
            {
                foreach (var route in new[] { UIElement.MouseLeftButtonDownEvent, UIElement.MouseLeftButtonUpEvent })
                    icon.RaiseEvent(new MouseButtonEventArgs(Mouse.PrimaryDevice, Environment.TickCount, MouseButton.Left) { RoutedEvent = route });
            }
            Click(primary);
            PresentationInput.KeyDown(primary, Key.Enter);
            foreach (var key in new[] { Key.Left, Key.Right, Key.Delete, Key.Back }) PresentationInput.KeyDown(primary, key);
            Check(selections.SequenceEqual(["activity", "activity"]) && edits.Count == 0, "The idle primary selects activity and has no keyboard edits");
            Preview(layout, running);
            Check(Find<Border>(editor, Primary) == primary && Descendants(primary).OfType<ActivityBadge>().Any(),
                "Activity changes the face without replacing the button");

            CompactProjection MissingFirst(CompactProjection value) => value with
            {
                Components = value.Components.Select(item => item.Id == first ? item with { Visible = false }
                    : item.Id == "warnings" ? item with { Visible = true } : item).ToArray()
            };
            var missing = MissingFirst(layout);
            Preview(missing, idle);
            editor.SetSelected(second);
            bool Highlighted() => Find<Border>(editor, Primary).Background is SolidColorBrush { Color.A: 77 };
            Check(editor.PrimaryQuota == second && Highlighted() && Ids(editor, "compact.tray.").SequenceEqual([Primary]),
                "When the leading reading disappears the next quota shares the primary chip and its selection");
            Preview(missing, running);
            Check(Highlighted(), "The idle quota stays mapped to the primary chip while tasks run");

            var separate = MissingFirst(await NativeCompactBar.Taskbar.ReadAsync(layout.Apply(new(), taskbar: true), ui.Language,
                ["codex"], snapshot.CompactContext, action: new("icons", Value: "separate")));
            bool checkFocus = !PresentationInput.SkipForeground("TaskbarSettingsChecks.TrayFocus");
            if (checkFocus) { host.Activate(); Find<Border>(editor, Primary).Focus(); }
            Preview(separate, idle);
            var badge = Find<Border>(editor, Primary);
            var own = Find<Border>(editor, "compact.tray." + first);
            var extra = Find<Border>(editor, "compact.tray." + second);
            var last = Find<Border>(editor, "compact.tray." + third);
            Check(Ids(editor, "compact.tray.").SequenceEqual([Primary, "compact.tray." + first, "compact.tray." + second, "compact.tray." + third])
                && badge.Parent is StackPanel tray && tray.Orientation == Orientation.Horizontal
                && UIElementAutomationPeer.CreatePeerForElement(tray)!.GetName() == ui.Text("windows.taskbar")
                && tray.Children.OfType<Border>().All(icon => icon.Focusable && icon.Child is TaskbarIconFace && AutomationProperties.GetName(icon).Length > 0),
                "Both lanes contribute named, focusable buttons in quota order");
            Check(extra.Background is SolidColorBrush { Color.A: 77 } && (!checkFocus || extra.IsKeyboardFocused)
                && own.ContextMenu != null && badge.ContextMenu == null, "The selected idle quota keeps focus on its separate chip");
            CheckIdleBadge(badge, separate, idle, running);
            var firstIcon = TaskbarLayout.Icons(separate.Settings)[1];
            Check(TaskbarIconFace.Drawing(firstIcon, separate, idle, new(false, "multicolor"), 16).Quota?.Rings
                is [{ Dimmed: true, Remaining: null }], "A separate quota without a reading keeps a faint ring");
            Check(!editor.BeginPointer("activity", new Point()) && !editor.BeginPointer(second, new Point()),
                "Neither primary nor extra icons start a drag");
            Click(extra);
            PresentationInput.KeyDown(extra, Key.Space);
            Check(selections.SequenceEqual(["activity", "activity", second, second]), "Clicks and keyboard activation select the same components");
            PresentationInput.KeyDown(last, Key.Right);
            Check(edits.Count == 0, "The last quota cannot move later");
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
                "Keys and menu skip activity and warnings, cross lanes and hide the extra quota");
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

            var moved = await NativeCompactBar.Taskbar.ReadAsync(separate.Apply(new(), taskbar: true), ui.Language, ["codex"], snapshot.CompactContext, action: earlier);
            editor.SetSelected(second); Preview(moved, idle);
            Check(Ids(editor, "compact.tray.").SequenceEqual([Primary, "compact.tray." + second, "compact.tray." + first, "compact.tray." + third])
                && Find<Border>(editor, "compact.tray." + second).Background is SolidColorBrush { Color.A: 77 },
                "Moving the second quota ahead of the first preserves its selection");
            Preview(await NativeCompactBar.Taskbar.ReadAsync(moved.Apply(new(), taskbar: true), ui.Language, ["codex"],
                snapshot.CompactContext, action: new("icons", Value: "single")), idle);
            Check(editor.PrimaryQuota == second && Highlighted(), "The reordered quota becomes the idle primary in One Icon");
            edits.Clear();
            extra.RaiseEvent(new KeyEventArgs(Keyboard.PrimaryDevice, PresentationSource.FromVisual(host), Environment.TickCount, Key.Delete)
                { RoutedEvent = Keyboard.KeyDownEvent });
            Choose(3);
            Check(!extra.IsEnabled && edits.Count == 0, "Retired quota chips cannot edit One Icon by key or menu");

            var quotas = await Show([first, second], [third, "warnings"]);
            Preview(await NativeCompactBar.Taskbar.ReadAsync(quotas.Apply(new(), taskbar: true), ui.Language, ["codex"],
                snapshot.CompactContext, action: new("icons", Value: "separate")), idle);
            PresentationInput.KeyDown(Find<Border>(editor, "compact.tray." + second), Key.Right);
            Check(edits.SequenceEqual([new CompactEdit("move", second, "trailing", "warnings")]),
                "A later move across lanes lands just after the next quota and before the following warning");
            Preview(quotas, idle);
            editor.SetSelected("activity");
            Check(!Highlighted(), "Activity that is not on the taskbar leaves the primary icon unhighlighted");
            editor.SetSelected("warnings");
            Check(Highlighted(), "Warnings on the taskbar highlight the primary icon");
            var unreadable = quotas with { Components = quotas.Components.Select(item => item with { Visible = item.Id == "warnings" }).ToArray() };
            Preview(unreadable, idle);
            editor.SetSelected(first);
            Check(Highlighted() && Descendants(Find<Border>(editor, Primary)).OfType<Image>().Any()
                && editor.PrimaryQuota == first && Ids(editor, "compact.tray.").SequenceEqual([Primary]),
                "With no visible quota the first quota stays selectable on the only logo chip");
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

    private static void CheckTrayFrame(CompactProjection layout, EngineSnapshot snapshot, EngineHeader running)
    {
        var live = snapshot with { Presentation = new([], 1, 1, 1, running), CompactWarnings = [new("ssh", null, true, null, null, "")] };
        var frame = new TrayIcons.Frame().Update(layout, live, pending: false, unavailable: false);
        var empty = new CompactProjection(1, [], [], [], [], [], [], [], false, null, null, null, null, null, []);
        Check(frame.Projection == layout && frame.Header == running && frame.HasWarning
            && frame.Update(empty, null, pending: true, unavailable: false) == frame,
            "A pending tray projection keeps the last drawing, task header and warning together");
        Check(frame.Update(empty, live, pending: false, unavailable: false) == default
            && frame.Update(empty, live, pending: true, unavailable: true) == default
            && frame.Update(layout, live, pending: false, unavailable: true) == default,
            "A failed request or stopped engine clears the whole frame for the fallback logo");
    }

    private static void CheckPreview(CompactLayoutEditorView editor, CompactProjection projection, EngineHeader header)
    {
        bool warning = projection.Components.Any(item => item.Id == "warnings" && item.Visible);
        var icons = TaskbarLayout.Icons(projection.Settings, header, warning, projection.VisibleQuotaIds);
        var chips = ((StackPanel)Find<Border>(editor, Primary).Parent).Children.OfType<Border>().ToArray();
        Check(chips.Length == icons.Length && chips.All(chip => chip.Opacity == 1)
            && (projection.Settings?.SeparateIcons == true || chips.Length == 1),
            "The preview contains exactly the tray icons at full opacity");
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
    private static void Select(RadioButton choice) =>
        ((ISelectionItemProvider)new RadioButtonAutomationPeer(choice).GetPattern(PatternInterface.SelectionItem)).Select();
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
