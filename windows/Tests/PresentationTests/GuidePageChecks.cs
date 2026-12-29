using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Automation.Provider;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using CodexPacer.Windows;

internal static class GuidePageChecks
{
    internal static async Task Run(string language, bool dark, string output)
    {
        var ui = UiText.For(language == "zh-Hans"); await using var engine = new EngineClient();
        await engine.StartAsync(Path.Combine(AppContext.BaseDirectory, "Engine/PacerEngine.exe"), true, language, referenceFixture: true);
        await PresentationWait.UntilAsync(() => engine.LatestSnapshot != null, "Guide samples require the first acknowledged demo snapshot");
        Task<GuideCatalog> Query(string? seen, bool welcome = false, string current = "4.2.4") => engine.QueryAsync<GuideCatalog>("guidePages", new { shell = new { guide = new GuideRequest(current, seen, 4, language, true, false, welcome, !welcome) } }, TimeSpan.FromSeconds(3));
        var catalog = await Query(null, true); int configured = 0, saved = 0; bool reject = false;
        var initial = new PreferencesStore(Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString("N"), "preferences.json")).Load();
        var session = new PreferencesSession(initial.Value, async value => { configured++; await engine.SendAsync("configure", value); }, _ => { saved++; if (!reject) return true; reject = false; return false; });
        var startup = new Startup(); var links = new List<Uri>(); var settingsActions = new List<string>(); int welcomeActions = 0;
        using var notifications = new NotificationSession(session, new DemoSystemNotifications(), action => action(), _ => { }, true);
        EngineSnapshot? snapshot = engine.LatestSnapshot;
        GuideContent Body(GuideCatalog value) => new(ui, session, startup, value, settingsActions.Add, () => welcomeActions++, engine, notifications, uri => { links.Add(uri); return true; }, () => snapshot);
        using var guideAppearance = new AppearanceFixture();
        guideAppearance.Set(guideAppearance.Current with { Animations = false });
        var body = Body(catalog); var window = new GuideWindow(ui, body, catalog, dark, guideAppearance) { ShowActivated = false, IsHitTestVisible = false };
        try
        {
            window.Show(); await Pump();
            Check(window.Title == ui.Text("welcome.window_title") && AutomationProperties.GetName(Find<StackPanel>(window, "welcome.progress")) == window.StepName(0), "Welcome title and first page are localized and announced");
            Check(window.ClientContent.ActualWidth == 720 && window.ClientContent.ActualHeight <= 580, "Welcome uses its 720 × 580 layout and fits shorter work areas");
            var highlights = Find<ScrollViewer>(window, "guide.highlights");
            void CheckWelcomeFits()
            {
                window.UpdateLayout();
                // A short work area can take height away from the normal page viewport.
                double clamped = 580 - window.ClientContent.ActualHeight;
                Check(highlights.ScrollableHeight <= clamped + .5 && (clamped > .5 || highlights.ComputedVerticalScrollBarVisibility != Visibility.Visible),
                    $"{language} {window.StepName(window.Step)} exceeds the welcome viewport by {highlights.ScrollableHeight} points");
            }
            CheckWelcomeFits();
            var highlightsPeer = UIElementAutomationPeer.CreatePeerForElement(highlights);
            Check(highlightsPeer.GetName() == window.StepName(0), "The welcome content UIA name identifies the first page");
            var map = Find<SampleSummary>(body, "welcome.bar");
            var badge = SelfAndDescendants(map).OfType<ActivityBadge>().First();
            Check(badge.RingMode == "average" && badge.CoreText == "2"
                && SelfAndDescendants(map).OfType<CompactQuotaGlyph>().Count() == 3
                && SelfAndDescendants(map).OfType<CompactQuotaGlyph>().All(ring => ring.Arrangement == "single")
                && !SelfAndDescendants(body).OfType<WarningMark>().Any(), "Both magnifiers use the island controls with one quota ring per example");
            Check(AutomationProperties.GetName(map).Contains(ui.Text("welcome.quota.on_track")) && !body.CarouselRunning,
                "The overview starts on track and stays still with animations off");
            var positionHighlight = Find<Border>(body, "welcome.customize.highlight.1");
            var positionCard = positionHighlight.Parent ?? throw new InvalidOperationException("Expected the Position & Expand card");
            var positionLabels = Descendants(positionCard).OfType<TextBlock>().Where(text => text.IsVisible).Select(text => text.Text).ToHashSet();
            Check(positionLabels.Contains(ui.Text("main.pane.position_expand")) && positionLabels.Contains(ui.Text("welcome.customize.position_windows")),
                "The Position & Expand card names the three Windows modes");
            var positionFrames = Descendants(positionCard).OfType<Viewbox>().Where(frame => frame.Child is Canvas).ToArray();
            Check(positionFrames.Length == 4 && positionFrames[0].Opacity == 1 && positionFrames.Skip(1).All(frame => frame.Opacity == 0),
                "The four position previews start on the attached island");
            var taskbarIcons = Descendants(positionFrames[3]).OfType<TaskbarIconFace>().ToArray();
            Check(taskbarIcons is [{ Badge.CoreText: "2" }, { Badge: null }]
                && Canvas.GetLeft(taskbarIcons[0]) + taskbarIcons[0].Width < Canvas.GetLeft(taskbarIcons[1])
                && Descendants(taskbarIcons[1]).OfType<CompactQuotaGlyph>().Single().RingCount == 1
                && !Descendants(positionFrames[3]).OfType<TextBlock>().Any(text => text.Text.Contains('%')),
                "The fourth preview shows a task badge followed by a separate quota ring without a percentage");
            Check(Find<Button>(window, "welcome.next").IsDefault && !Has(window, "welcome.back"), "The first page offers only Continue");
            Capture(window.ClientContent, Path.Combine(output, "pages-welcome-1-" + language + (dark ? "-dark" : "-light") + ".png"));
            if (language == "en" && !dark)
            {
                guideAppearance.Set(guideAppearance.Current with { Animations = true });
                await Until(() => positionHighlight.Opacity == 1 && positionFrames[1].Opacity == 1);
                await Until(() => AutomationProperties.GetName(map).Contains(ui.Text("welcome.quota.fast")));
                var paceRings = SelfAndDescendants(map).OfType<CompactQuotaGlyph>().ToArray();
                await Until(() => paceRings[1].Opacity == 0 && paceRings[2].Opacity == 1);
                await Until(() => positionFrames[3].Opacity == 1 && Find<Border>(body, "welcome.customize.highlight.0").Opacity == 1);
                Capture(window.ClientContent, Path.Combine(output, "pages-welcome-1-taskbar-frame-en-light.png"));
                window.Hide(); await Pump(); Check(!body.CarouselRunning, "Hiding the overview stops its timer");
                window.Show(); await Pump(); Check(body.CarouselRunning, "Showing the overview resumes its timer");
            }
            Space(Find<Button>(window, "welcome.next")); await Pump();
            Check(AutomationProperties.GetName(Find<StackPanel>(window, "welcome.progress")) == window.StepName(1) && highlightsPeer.GetName() == ui.Text("welcome.task.title"),
                "Space on Continue announces Reading a Task on the same content peer");
            CheckWelcomeFits();
            var row = SelfAndDescendants(body).OfType<TaskRow>().Single();
            Check(row.LayoutTransform is ScaleTransform { ScaleX: 1.55, ScaleY: 1.55 } && !row.Focusable
                && SelfAndDescendants(body).OfType<TaskStatusIcon>().Count() == 7, "The enlarged row and all six examples use the task status icon");
            foreach (var sample in catalog.Samples!.Tasks)
                Check(SelfAndDescendants(body).OfType<TextBlock>().Any(label => label.Text == ui.Text("welcome.task.state." + sample.State)),
                    "Each ring state has its localized label");
            if (guideAppearance.Current.Animations) await Until(() => body.GuideFocus == TaskGuidePart.Progress);
            guideAppearance.Set(guideAppearance.Current with { Animations = false }); await Pump();
            foreach (var part in Enum.GetValues<TaskGuidePart>())
            {
                Invoke(Find<Button>(body, "welcome.pin." + part)); await Pump();
                var (ringInk, contextInk, glyphInk) = row.StatusIcon.GuideOpacities;
                Check(ringInk == (part == TaskGuidePart.Progress ? 1 : 0.16) && contextInk == (part == TaskGuidePart.Context ? 1 : 0.16)
                    && glyphInk == (part == TaskGuidePart.Status ? 1 : 0.16), "The ring, context water and status glyph dim independently");
                Check(body.GuideFocus == part && row.TitleLine.Opacity == (part == TaskGuidePart.Status ? 1 : 0.16)
                    && row.SpeedReading.Opacity == (part == TaskGuidePart.Speed ? 1 : 0.16)
                    && row.TimeReading.Opacity == (part == TaskGuidePart.Time ? 1 : 0.16)
                    && row.ModelLine.Opacity == (part == TaskGuidePart.Model ? 1 : 0.16), "Each button spotlights its own row fields immediately");
            }
            Invoke(Find<Button>(body, "welcome.legend.Model")); await Pump();
            Check(body.GuideFocus == null && row.SpeedReading.Opacity == 1, "Choosing the active part again restores the whole row");
            guideAppearance.Set(guideAppearance.Current with { Animations = true }); await Pump();
            Check(!body.CarouselRunning, "Restoring motion after a manual pick leaves automatic highlighting off");
            guideAppearance.Set(guideAppearance.Current with { Animations = false }); await Pump();
            Capture(window.ClientContent, Path.Combine(output, "pages-welcome-2-" + language + (dark ? "-dark" : "-light") + ".png"));
            Invoke(Find<Button>(window, "welcome.next")); await Pump();
            var client = (Grid)window.ClientContent;
            Check(!client.Children.OfType<DecorativeImage>().Any() && highlights.Opacity == 1, "Reduced motion switches directly to the placement page");
            guideAppearance.Set(guideAppearance.Current with { Animations = true }); await Pump();
            Find<Button>(window, "welcome.back").RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            var picture = client.Children.OfType<DecorativeImage>().Single();
            var dpi = VisualTreeHelper.GetDpi(highlights);
            Check(picture is { IsHitTestVisible: false, HasAnimatedProperties: true } && Grid.GetRow(picture) == Grid.GetRow(highlights)
                && Grid.GetRowSpan(picture) == 1 && picture.Source is BitmapSource bitmap
                && bitmap.PixelWidth == Math.Ceiling(highlights.ActualWidth * dpi.DpiScaleX) && bitmap.PixelHeight == Math.Ceiling(highlights.ActualHeight * dpi.DpiScaleY)
                && highlights.Opacity == 0, "The noninteractive snapshot covers only the scroller while the new page waits at zero opacity");
            Check(!body.CarouselRunning, "A manual pick survives leaving and reopening the task page");
            Find<Button>(window, "welcome.next").RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            var replacement = client.Children.OfType<DecorativeImage>().Single();
            Check(replacement != picture && highlights.Opacity == 0, "A second switch replaces the outgoing picture and starts the new page transparent");
            await Until(() =>
            {
                Check(!client.Children.Contains(replacement) || replacement.Opacity == 0 || highlights.Opacity == 0, "The two pages never fade through each other");
                return !client.Children.OfType<DecorativeImage>().Any() && highlights.Opacity == 1;
            });
            Find<Button>(window, "welcome.back").RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            guideAppearance.Set(guideAppearance.Current with { Animations = false }); await Pump();
            Check(!client.Children.OfType<DecorativeImage>().Any() && highlights.Opacity == 1, "Turning motion off immediately removes the picture and reveals the page");
            Invoke(Find<Button>(window, "welcome.next")); await Pump();
            // The cards stay disabled until the save finishes, which can outlast the preference change on a slow runner.
            var notch = Find<RadioButton>(window, "welcome.mode.notch"); var free = Find<RadioButton>(window, "welcome.mode.free");
            var taskbar = Find<RadioButton>(window, "welcome.mode.taskbar");
            Check(Descendants(taskbar).OfType<TaskbarIconFace>().Count() == 2, "Welcome illustrates Separate Icons");
            var layoutHint = Find<TextBlock>(window, "welcome.placement.taskbar_layout");
            var popups = Find<CheckBox>(window, "welcome.placement.popups");
            var sound = Find<CheckBox>(window, "welcome.placement.alertSound");
            window.UpdateLayout();
            double pageHeight = body.DesiredSize.Height, alertTop = popups.TranslatePoint(new Point(), window).Y;
            void CheckPlacement(bool inTaskbar)
            {
                CheckWelcomeFits();
                Check(layoutHint.IsVisible == inTaskbar && layoutHint.Text == ui.Text("windows.welcome.taskbar_layout")
                    && (!inTaskbar || layoutHint.ActualHeight > 0 && layoutHint.ActualHeight < 2 * layoutHint.FontSize),
                    "Only Taskbar shows the localized Layout hint on one line");
                Check(popups.IsVisible && sound.IsVisible && popups.Parent is Grid popupRow && sound.Parent is Grid soundRow
                    && popupRow.Parent == soundRow.Parent && Math.Abs(soundRow.TranslatePoint(new Point(), popupRow).Y - popupRow.ActualHeight - 1) < .5,
                    "Alert sound sits directly below pop-up alerts in the same card, separated by one hairline");
                Check(Math.Abs(body.DesiredSize.Height - pageHeight) < .5 && Math.Abs(popups.TranslatePoint(new Point(), window).Y - alertTop) < .5,
                    "Choosing a mode keeps the placement page height and the alert switches in place");
            }
            Check(!initial.Unavailable && session.Current.DisplayMode == "floating" && free.IsChecked == true
                && notch.IsChecked == false && taskbar.IsChecked == false && saved == 0, "Welcome reflects a fresh profile without saving a choice");
            Check(popups.IsChecked == true && sound.IsChecked == true && AutomationProperties.GetName(sound) == ui.Text("main.notify.alert_sound"),
                "A fresh profile shows both alert switches on");
            CheckPlacement(false);
            var soundInfo = Find<Button>(window, "welcome.placement.alertSound.info");
            var soundDetail = Descendants(body).OfType<TextBlock>().Single(text => text.Text == ui.Text("main.notify.alert_sound_info"));
            Check(soundInfo.IsVisible && !soundDetail.IsVisible && AutomationProperties.GetHelpText(sound) == soundDetail.Text,
                "The alert sound explanation starts behind its info button and supplies the switch's help text");
            Invoke(soundInfo); await Pump();
            Check(soundDetail.IsVisible, "The alert sound info button opens the localized explanation");
            Invoke(soundInfo); await Pump();
            int beforeSound = saved;
            Toggle(sound); await Until(() => !session.Current.TaskAlertSound && sound.IsEnabled);
            Check(saved == beforeSound + 1 && sound.IsChecked == false && session.Current.IslandAlertPopups,
                "Turning off alert sound saves the change and leaves pop-up alerts on");
            var alertsWindow = new SettingsWindow(ui, session, startup, true, dark, engine, notifications: notifications, appearanceSource: guideAppearance)
                { AllowClose = true, ShowActivated = false, IsHitTestVisible = false };
            try
            {
                alertsWindow.Show(); await alertsWindow.NavigateAsync("notifications"); await Pump();
                var otherSound = Find<CheckBox>(alertsWindow, "settings.reminders.alertSound");
                Check(otherSound.IsChecked == false, "Settings opens with the sound choice made in Welcome");
                Toggle(otherSound); await Until(() => session.Current.TaskAlertSound && otherSound.IsEnabled);
                Check(sound.IsChecked == true, "The open welcome guide follows a sound edit in Alerts & Notifications");
            }
            finally { alertsWindow.Close(); }
            Select(notch); await Until(() => session.Current.DisplayMode == "notch" && notch.IsEnabled && free.IsEnabled);
            Check(notch.IsChecked == true && free.IsChecked == false, "Choosing the island mode saves at once");
            CheckPlacement(false);
            var hide = Find<RadioButton>(window, "welcome.placement.hide.idle");
            var click = Find<RadioButton>(window, "welcome.placement.expand.click");
            Select(hide); await Until(() => session.Current.IslandHideMode == "idle" && hide.IsEnabled);
            Select(click); await Until(() => session.Current.IslandExpandMode == "click" && click.IsEnabled);
            bool wasOn = session.Current.IslandAlertPopups;
            Toggle(popups); await Until(() => session.Current.IslandAlertPopups != wasOn && popups.IsEnabled);
            Select(taskbar); await Until(() => session.Current.TaskbarMode && taskbar.IsEnabled);
            Check(taskbar.IsChecked == true && !hide.IsVisible && !click.IsVisible && popups.IsChecked == false && sound.IsChecked == true
                && session.Current.DisplayMode == "notch" && session.Current.IslandHideMode == "idle" && session.Current.IslandExpandMode == "click",
                "Welcome saves Taskbar and keeps the independent alert choices and saved island settings");
            CheckPlacement(true);
            Capture(window.ClientContent, Path.Combine(output, "pages-welcome-taskbar-" + language + (dark ? "-dark" : "-light") + ".png"));
            // Exercise the Windows 11 overflow message even on a machine without hidden icons.
            var promotion = Find<TaskbarPromotionHint>(window, "welcome.placement.taskbar_hidden");
            promotion.Visibility = Visibility.Visible;
            CheckPlacement(true);
            Check(promotion.IsVisible && promotion.TranslatePoint(new Point(), body).Y >= layoutHint.TranslatePoint(new Point(0, layoutHint.ActualHeight), body).Y,
                "The Layout hint leaves room for the taskbar settings link and hidden-icon message");
            Select(free); await Until(() => session.Current.DisplayMode == "floating" && notch.IsEnabled && free.IsEnabled);
            Check(!session.Current.TaskbarMode && !hide.IsEnabled && click.IsVisible && click.IsEnabled,
                "Free Move restores the island choices and keeps the hide choices disabled");
            CheckPlacement(false);
            foreach (bool enabled in new[] { true, false })
            {
                await session.ChangeAsync(p => p with { TaskbarMode = enabled });
                Check(taskbar.IsChecked == enabled && free.IsChecked == !enabled, "Welcome follows a mode edit from another window");
                CheckPlacement(enabled);
            }
            Capture(window.ClientContent, Path.Combine(output, "pages-welcome-3-" + language + (dark ? "-dark" : "-light") + ".png"));
            // A service not found on this computer folds below the others. Its disclosure style comes from the
            // guide window's resources; looking it up in the application's crashed every such onboarding.
            snapshot = engine.LatestSnapshot! with { Modules = new[] { new EngineModule("codex", "automatic", true, true, Prominent: true),
                new EngineModule("claude", "automatic", true, true, Prominent: true), new EngineModule("deepseek", "automatic", true, true, Prominent: true),
                new EngineModule("workbuddy-ai", "enabled", false, true, DisplayName: "WorkBuddy AI", Prominent: true) } };
            Invoke(Find<Button>(window, "welcome.next")); await Pump();
            Check(AutomationProperties.GetName(Find<StackPanel>(window, "welcome.progress")) == window.StepName(3), "Continue reaches the services page");
            CheckWelcomeFits();
            var more = Find<Expander>(window, "welcome.modules.more");
            Check(!more.IsExpanded && more.Style == window.FindResource("SettingsDisclosure")
                && (string)more.Header == ui.Text("welcome.modules.more").Replace("%ld", "1", StringComparison.Ordinal), "Services not found here fold under a styled disclosure");
            guideAppearance.Set(guideAppearance.Current with { Animations = true }); await Pump();
            more.IsExpanded = true;
            Check(client.Children.OfType<DecorativeImage>().Count() == 1 && highlights.Opacity == 0, "Opening the services disclosure uses the page transition");
            await Until(() => !client.Children.OfType<DecorativeImage>().Any() && highlights.Opacity == 1);
            Check(Equals(more.Header, ui.Text("welcome.modules.less")) && Has(window, "welcome.module.workbuddy-ai"), "Opening the fold shows the services not found here");
            guideAppearance.Set(guideAppearance.Current with { Animations = false }); await Pump();
            more.IsExpanded = false; await Pump();
            foreach (string provider in new[] { "codex", "claude", "deepseek" })
            {
                var toggle = Find<CheckBox>(window, "welcome.module." + provider); Toggle(toggle);
                await Until(() => !toggle.IsEnabled || session.Current.ProviderModes[provider] != "automatic");
                await Until(() => toggle.IsEnabled);
                Check(session.Current.ProviderModes[provider] == (toggle.IsChecked == true ? "enabled" : "disabled"), "Each module saves an explicit enabled or disabled choice");
            }
            var codex = Find<CheckBox>(window, "welcome.module.codex"); var beforeRejected = session.Current;
            reject = true; Toggle(codex); await Until(() => !reject && codex.IsEnabled);
            Check(session.Current == beforeRejected && Find<TextBlock>(body, "guide.issue").Text == ui.Text("windows.settings.save_failed"), "Rejected module changes restore the acknowledged profile and show an accessible error");
            await session.ChangeAsync(p => p with { ProviderModes = new(p.ProviderModes) { ["codex"] = "enabled", ["claude"] = "enabled", ["deepseek"] = "enabled" } });
            snapshot = engine.LatestSnapshot! with { Modules = new[] { new EngineModule("codex", "enabled", false, true), new EngineModule("claude", "enabled", true, true), new EngineModule("deepseek", "enabled", true, true) },
                ClaudeConnection = new("qa-context", true, false, false, true, "workspaceNeeded", null), Wallet = null };
            body.Refresh(); window.UpdateLayout();
            Find<Expander>(window, "welcome.modules.more").IsExpanded = true; await Pump();
            Check(Find<TextBlock>(window, "welcome.module.codex.status").Text == ui.Text("welcome.module.codex_missing")
                && Find<Button>(window, "welcome.module.claude.action").Content!.ToString() == ui.Text("claude.quota.choose_workspace"), "Missing installation and workspace states each show the matching single action");
            Invoke(Find<Button>(window, "welcome.module.claude.action")); await Pump(); Check(settingsActions.Last() == "claude", "Workspace actions dispatch to the provider coordinator boundary");
            Capture(window.ClientContent, Path.Combine(output, "pages-welcome-4-" + language + (dark ? "-dark" : "-light") + ".png"));
            Invoke(Find<Button>(window, "welcome.next")); await Pump();
            Check(AutomationProperties.GetName(Find<StackPanel>(window, "welcome.progress")) == window.StepName(4) && Has(window, "guide.done") && !Has(window, "welcome.next"),
                "The last page finishes with Done");
            Check(Find<StackPanel>(window, "welcome.codexSetup").IsVisible && Has(window, "guide.codexSetup.allow.state"),
                "With Codex on, the last page leads with Codex's two steps");
            CheckWelcomeFits();
            Check(!Has(window, "welcome.collaboration") && Find<Button>(body, "welcome.collapsed").Content?.ToString() == ui.Text("welcome.go"),
                "The last page omits the collaboration switch and uses Go for the collapsed bar editor");
            Check(Find<StackPanel>(body, "welcome.codexSetup").TranslatePoint(new Point(), body).Y
                < Find<CheckBox>(body, "welcome.rings").TranslatePoint(new Point(), body).Y, "Codex setup precedes the choices");
            var both = snapshot;
            snapshot = both with { Modules = both.Modules!.Select(module => module with { Enabled = module.Provider != "codex" }).ToArray() };
            body.Refresh(); Check(!Find<StackPanel>(body, "welcome.codexSetup").IsVisible, "Turning Codex off hides both setup steps");
            snapshot = both; body.Refresh();
            var rings = Find<CheckBox>(window, "welcome.rings"); Toggle(rings);
            await Until(() => !session.Current.ClaudeProgressRing && !session.Current.CodexProgressRing && !session.Current.DeepSeekProgressRing && rings.IsEnabled);
            Toggle(rings);
            await Until(() => session.Current.ClaudeProgressRing && session.Current.CodexProgressRing && session.Current.DeepSeekProgressRing && rings.IsEnabled);
            Check(rings.IsChecked == true, "One switch turns every service's progress ring on or off");
            var notificationSwitch = Find<CheckBox>(window, "welcome.notifications");
            Toggle(notificationSwitch); await Until(() => notifications.DesiredEnabled && !notifications.IsChanging && notificationSwitch.IsEnabled);
            Check(session.Current.SystemNotifications, "The welcome notification switch uses the existing permission and preference coordinator");
            Toggle(Find<CheckBox>(window, "welcome.startup")); Check(startup.Enabled && startup.Calls == 1, "Open at Login uses the injected OS registration without an invented preference");
            startup.Blocked = true; body.Refresh(); Check(Find<TextBlock>(window, "welcome.system.status").Text == ui.Text("windows.settings.startup_disabled"), "Blocked OS startup state remains visible");
            Invoke(Find<Button>(window, "welcome.collapsed")); await Pump(); Check(settingsActions.Last() == "collapsedBar", "The collapsed-bar shortcut navigates to its settings pane");
            Capture(window.ClientContent, Path.Combine(output, "pages-welcome-5-" + language + (dark ? "-dark" : "-light") + ".png"));
            Invoke(Find<Button>(window, "welcome.back")); await Pump(); Check(AutomationProperties.GetName(Find<StackPanel>(window, "welcome.progress")) == window.StepName(3), "Back returns one page");
            Check(highlightsPeer.GetName() == window.StepName(3), "Returning updates the retained content peer");
            Invoke(Find<Button>(window, "welcome.next")); await Pump();
            Invoke(Find<Button>(window, "guide.done")); await Pump(); Check(!window.IsVisible, "The default Done action closes the guide");
        }
        finally { window.Close(); }
        var note = await Query("3.0.0"); var noteBody = Body(note); var noteWindow = new GuideWindow(ui, noteBody, note, dark) { ShowActivated = false, IsHitTestVisible = false };
        try
        {
            noteWindow.Show(); await Pump(); var scroll = Find<ScrollViewer>(noteWindow, "guide.highlights");
            Check(noteWindow.ClientContent.ActualHeight <= 640.1 && scroll.ScrollableHeight > 0, "Cumulative highlights obey the 640-point cap and scroll inside the fixed chrome");
            Capture(noteWindow.ClientContent, Path.Combine(output, "pages-whats-new-" + language + (dark ? "-dark" : "-light") + ".png"));
            var done = Find<Button>(noteWindow, "guide.done"); double footerBefore = done.TranslatePoint(new Point(), noteWindow).Y;
            scroll.ScrollToEnd(); await Pump(); Check(Math.Abs(done.TranslatePoint(new Point(), noteWindow).Y - footerBefore) < .1, "Scrolling highlights cannot move the title or footer");
            int beforeHostControl = configured; var appButtons = Find<CheckBox>(noteWindow, "guide.control.showAppButtons");
            Toggle(appButtons); await Until(() => !session.Current.ShowAppButtons && appButtons.IsEnabled);
            Check(configured == beforeHostControl && session.Current.WhatsNewVersion == null, "A release control applies its setting without configuring collectors or marking notes as read");
            var embedded = Find<CheckBox>(noteWindow, "guide.control.showEmbeddedSessions");
            Check(embedded.IsEnabled && AutomationProperties.GetName(embedded).Length > 0
                && AutomationProperties.GetHelpText(embedded) == note.Releases.SelectMany(value => value.Items).Single(value => value.Control == "showEmbeddedSessions").Detail,
                "The combined embedded-session switch retains its accessible title and release detail after becoming available");
            Toggle(embedded); await Until(() => !session.Current.ShowEmbeddedCodexSessions && !session.Current.ShowEmbeddedClaudeSessions && embedded.IsEnabled);
            Check(embedded.IsChecked == false && session.Current.WhatsNewVersion == null, "The combined release switch disables both providers without marking the note seen");
            Toggle(embedded); await Until(() => session.Current.ShowEmbeddedCodexSessions && session.Current.ShowEmbeddedClaudeSessions && embedded.IsEnabled);
            Check(embedded.IsChecked == true, "The same control restores both independent provider choices");
            Check(SelfAndDescendants(noteBody).OfType<TextBlock>().Any(text => text.Text == ui.Text("windows.settings.open_at_login_detail")),
                "The login highlight uses the existing Windows caption while retaining the shared release entry");
            Invoke(Find<Button>(noteWindow, "guide.releaseNotes")); await Pump(); Check(links.Last().AbsoluteUri == note.Links["releaseNotes"], "Release Notes reaches the public default-browser boundary");
            Check(note.Releases[0].Version == "4.2.4" && SelfAndDescendants(noteBody).OfType<TextBlock>().Any(text => text.Text == ui.Text("whats_new.free_move")),
                "The upgrade window leads with the shared Free Move highlight");
            Escape(noteWindow); Check(!noteWindow.IsVisible, "Escape closes What's New");
        }
        finally { noteWindow.Close(); }
        // 4.4: each highlight shows its title, its explanation waits behind ⓘ, and a setting's page is one link away.
        var fresh = await Query("4.3.2", current: "4.4.0"); var freshBody = Body(fresh); var freshWindow = new GuideWindow(ui, freshBody, fresh, dark) { ShowActivated = false, IsHitTestVisible = false };
        try
        {
            freshWindow.Show(); await Pump();
            var detail = SelfAndDescendants(freshBody).OfType<TextBlock>().Single(text => text.Text == ui.Text("whats_new.arrange_items_detail"));
            Check(fresh.Releases[0].Version == "4.4.0" && !detail.IsVisible, "The update note shows titles and keeps explanations closed");
            Invoke(SelfAndDescendants(freshBody).OfType<Button>().First(button => AutomationProperties.GetName(button) == ui.Text("main.info").Replace("%@", ui.Text("whats_new.arrange_items"), StringComparison.Ordinal)));
            await Pump(); Check(detail.IsVisible, "Its info button opens the explanation under the row");
            Capture(freshWindow.ClientContent, Path.Combine(output, "pages-whats-new-4.4-" + language + (dark ? "-dark" : "-light") + ".png"));
            foreach (var (control, pane) in new[] { ("openExpandedPanel", "expandedPanel"), ("openCollapsedBar", "collapsedBar"), ("openAppearance", "appearance") })
            { Invoke(Find<Button>(freshWindow, "guide.control." + control)); await Pump(); Check(settingsActions.Last() == pane, "A highlight's Settings link opens its page"); }
            Check(SelfAndDescendants(freshBody).OfType<FrameworkElement>().Count(value => AutomationProperties.GetAutomationId(value).StartsWith("guide.control.", StringComparison.Ordinal)) == 3,
                "Only the three settings highlights carry a link");
        }
        finally { freshWindow.Close(); }
        // 4.6.1: the Codex setup follows the hooks' state, and the button under it reads Later until both steps are done.
        var setup = await engine.QueryAsync<GuideCatalog>("guidePages", new { shell = new { guide = new GuideRequest("4.6.1", "4.6.0", 4, language, true, false, false, true, new[] { "codex" }) } }, TimeSpan.FromSeconds(3));
        var started = new List<string>();
        var setupBody = new GuideContent(ui, session, startup, setup, settingsActions.Add, () => welcomeActions++, engine, notifications, uri => { links.Add(uri); return true; }, () => snapshot,
            start: target => { started.Add(target); return true; });
        var setupWindow = new GuideWindow(ui, setupBody, setup, dark) { ShowActivated = false, IsHitTestVisible = false };
        try
        {
            setupWindow.Show(); await Pump();
            string State(string step) => Find<TextBlock>(setupWindow, "guide.codexSetup." + step + ".state").Text;
            Button Action(string step) => Find<Button>(setupWindow, "guide.codexSetup." + step + ".action");
            string Done() => (string)Find<Button>(setupWindow, "guide.done").Content;
            async Task Hooks(string state, bool? opens = null) { snapshot = engine.LatestSnapshot! with { CodexHooks = new CodexHooks(state, null, opens) }; setupBody.Refresh(); await Pump(); }
            string Suffix(string name) => "pages-whats-new-codex-" + name + "-" + language + (dark ? "-dark" : "-light") + ".png";
            Check(setup.Releases.Count == 1 && setup.Releases[0].Version == "4.6.1" && setup.Releases[0].Items.Single().Control == "codexHooksSetup",
                "The 4.6.1 note is the Codex setup alone: " + string.Join(",", setup.Releases.Select(value => value.Version + ":" + string.Join("/", value.Items.Select(item => item.Control)))));
            Check(Has(setupWindow, "guide.codexSetup.reason") && Find<TextBlock>(setupWindow, "guide.codexSetup.reason").Text == ui.Text("whats_new.codex_setup.reason"),
                "The 4.6.1 note says why in one line above the steps");
            bool Hint() => SelfAndDescendants(setupBody).OfType<Button>().Any(button => button.IsVisible
                && AutomationProperties.GetName(button) == ui.Text("main.info").Replace("%@", ui.Text("whats_new.codex_setup.update"), StringComparison.Ordinal));
            await Hooks("needsCodexUpdate", true);
            Check(State("update") == ui.Text("whats_new.codex_setup.update_needed") && Action("update").IsVisible && State("allow") == ui.Text("whats_new.codex_setup.allow_waiting")
                && !Action("allow").IsVisible && Done() == ui.Text("whats_new.codex_setup.later"), "An old Codex asks for its update first, and closing reads Later");
            Invoke(Action("update")); await Pump();
            Check(started.Last() == GuideContent.CodexApplication && Hint(), "Update opens Codex itself, which offers its own update; how to check waits behind its info button");
            Capture(setupWindow.ClientContent, Path.Combine(output, Suffix("update")));
            await Hooks("needsCodexUpdate");
            Invoke(Action("update")); await Pump();
            Check(started.Last() == GuideContent.CodexPage && !Hint(), "The Codex CLI alone gets Codex's page, without the Store hint");
            await Hooks("needsApproval", true);
            Check(State("update") == ui.Text("whats_new.codex_setup.update_ready") && !Action("update").IsVisible && Action("allow").IsVisible
                && (string)Action("allow").Content == ui.Text("codex.hooks.open") && State("allow") == ui.Text("whats_new.codex_setup.allow_detail"), "Approval offers Open Codex");
            Capture(setupWindow.ClientContent, Path.Combine(output, Suffix("allow")));
            await Hooks("needsApproval", false);
            Check(State("allow") == ui.Text("whats_new.codex_setup.allow_manual") && !Action("allow").IsVisible, "Without Codex Desktop the step says what to do in Codex");
            await Hooks("installFailed");
            Check(State("allow") == ui.Text("whats_new.codex_setup.failed") && (string)Action("allow").Content == ui.Text("connections.retry"), "A failed setup offers Retry");
            await Hooks("running");
            Check(State("update") == ui.Text("whats_new.codex_setup.update_ready") && State("allow") == ui.Text("whats_new.codex_setup.done")
                && !Action("allow").IsVisible && Done() == ui.Text("whats_new.done"), "Both steps done, the button reads Continue");
            Capture(setupWindow.ClientContent, Path.Combine(output, Suffix("done")));
            await Hooks("settingUp");
            Check(State("update") == ui.Text("whats_new.codex_setup.checking") && Done() == ui.Text("whats_new.codex_setup.later"), "Setup in progress checks first");
        }
        finally { setupWindow.Close(); }
        // 4.7: Codex for Claude opens after an update only with the Claude module on; its Settings link opens Collaboration, where the guide waits.
        Task<GuideCatalog> Upgrade(params string[] on) => engine.QueryAsync<GuideCatalog>("guidePages",
            new { shell = new { guide = new GuideRequest("4.7.0", "4.6.2", 4, language, false, false, false, false, on) } }, TimeSpan.FromSeconds(3));
        var pair = await Upgrade("claude", "codex"); var withoutClaude = await Upgrade("codex");
        Check(pair.Page == "whatsNew" && pair.Releases.Count == 1 && pair.Releases[0].Version == "4.7.0" && pair.Releases[0].Items.Single().Control == "openCollaboration"
            && withoutClaude.Page == null, "The 4.7.0 note is Codex for Claude alone, and stays closed without the Claude module: " + pair.Page + " "
            + string.Join(",", pair.Releases.Select(value => value.Version + ":" + string.Join("/", value.Items.Select(item => item.Control)))) + " / " + withoutClaude.Page);
        var pairBody = Body(pair); var pairWindow = new GuideWindow(ui, pairBody, pair, dark) { ShowActivated = false, IsHitTestVisible = false };
        try
        {
            pairWindow.Show(); await Pump();
            Invoke(Find<Button>(pairWindow, "guide.control.openCollaboration")); await Pump();
            Check(settingsActions.Last() == "collaboration", "Its Settings link opens Collaboration");
            Capture(pairWindow.ClientContent, Path.Combine(output, "pages-whats-new-4.7-" + language + (dark ? "-dark" : "-light") + ".png"));
        }
        finally { pairWindow.Close(); }
        // 4.5: WorkBuddy, the Module Library and remote Codex progress; only the library links to a page.
        var modules = await Query("4.4.4", current: "4.5.0"); var modulesBody = Body(modules);
        var modulesWindow = new GuideWindow(ui, modulesBody, modules, dark) { ShowActivated = false, IsHitTestVisible = false };
        try
        {
            modulesWindow.Show(); await Pump();
            var missing = new[] { "whats_new.workbuddy", "whats_new.module_library", "whats_new.remote_progress" }
                .Where(key => !SelfAndDescendants(modulesBody).OfType<TextBlock>().Any(text => text.Text == ui.Text(key))).ToArray();
            Check(modules.Releases.Count > 0 && modules.Releases[0].Version == "4.5.0" && missing.Length == 0,
                "The 4.5 note leads with its three highlights: " + string.Join(",", modules.Releases.Select(release => release.Version)) + " missing " + string.Join(",", missing));
            Invoke(Find<Button>(modulesWindow, "guide.control.openModules")); await Pump();
            Check(settingsActions.Last() == "modules", "The Module Library highlight opens the Module Library");
            Check(SelfAndDescendants(modulesBody).OfType<FrameworkElement>().Count(value => AutomationProperties.GetAutomationId(value).StartsWith("guide.control.", StringComparison.Ordinal)) == 1,
                "Only the Module Library highlight carries a link");
            Capture(modulesWindow.ClientContent, Path.Combine(output, "pages-whats-new-4.5-" + language + (dark ? "-dark" : "-light") + ".png"));
        }
        finally { modulesWindow.Close(); }
        // 4.8: Antigravity, subagent lines and click to open; Antigravity links to the Module Library and click to open to Expanded Panel.
        var antigravity = await Query("4.7.0", current: "4.8.0"); var antigravityBody = Body(antigravity);
        var antigravityWindow = new GuideWindow(ui, antigravityBody, antigravity, dark) { ShowActivated = false, IsHitTestVisible = false };
        try
        {
            antigravityWindow.Show(); await Pump();
            var highlights = antigravity.Releases.FirstOrDefault()?.Items ?? [];
            var titles = new[] { "whats_new.antigravity", "whats_new.subagent_lines", "whats_new.click_to_open" };
            Check(antigravity.Releases.Count > 0 && antigravity.Releases[0].Version == "4.8.0"
                && highlights.Select(item => item.Title).SequenceEqual(titles.Select(ui.Text))
                && titles.All(key => SelfAndDescendants(antigravityBody).OfType<TextBlock>().Any(text => text.Text == ui.Text(key))),
                "The 4.8 note leads with its three localized highlights: " + string.Join(",", antigravity.Releases.Select(release => release.Version)));
            // An unknown symbol would quietly fall back to the sparkle, so each highlight must draw its own glyph.
            var drawn = SelfAndDescendants(antigravityBody).OfType<IconGlyph>().Where(glyph => glyph.IsVisible && glyph.ActualWidth > 0).Select(glyph => glyph.Symbol).ToArray();
            Check(highlights.Select(item => item.Symbol).SequenceEqual(["sparkle", "person.2", "cursorarrow.rays"])
                && highlights.All(item => IconGlyph.Has(item.Symbol) && drawn.Contains(item.Symbol)), "Each 4.8 highlight draws its own icon");
            Invoke(Find<Button>(antigravityWindow, "guide.control.openModules")); await Pump();
            Check(settingsActions.Last() == "modules", "The Antigravity highlight opens the Module Library");
            Invoke(Find<Button>(antigravityWindow, "guide.control.openExpandedPanel")); await Pump();
            Check(settingsActions.Last() == "position", "The click-to-open highlight opens Position & Expand");
            Check(SelfAndDescendants(antigravityBody).OfType<FrameworkElement>().Count(value => AutomationProperties.GetAutomationId(value).StartsWith("guide.control.", StringComparison.Ordinal)) == 2,
                "Only the Antigravity and click-to-open highlights carry a link");
            Capture(antigravityWindow.ClientContent, Path.Combine(output, "pages-whats-new-4.8-" + language + (dark ? "-dark" : "-light") + ".png"));
        }
        finally { antigravityWindow.Close(); }
        var context = await Query("4.8.0", current: "4.9.0"); var contextBody = Body(context);
        var contextWindow = new GuideWindow(ui, contextBody, context, dark) { ShowActivated = false, IsHitTestVisible = false };
        try
        {
            contextWindow.Show(); await Pump();
            string title = ui.Text("whats_new.context_usage");
            Check(context.Releases is [{ Version: "4.9.0", Items: [var item] }] && item.Title == title
                && item.Detail == ui.Text("whats_new.context_usage_detail") && item.Symbol == "circle.bottomhalf.filled" && item.Control == "openExpandedPanel"
                && SelfAndDescendants(contextBody).OfType<TextBlock>().Any(text => text.IsVisible && text.Text == title),
                "The 4.9 note shows one localized context usage highlight");
            Check(IconGlyph.Has("circle.bottomhalf.filled") && SelfAndDescendants(contextBody).OfType<IconGlyph>()
                .Any(glyph => glyph.IsVisible && glyph.ActualWidth > 0 && glyph.Symbol == "circle.bottomhalf.filled"), "The context highlight draws the half-filled circle");
            int before = settingsActions.Count;
            Invoke(Find<Button>(contextWindow, "guide.control.openExpandedPanel")); await Pump();
            Check(settingsActions.Skip(before).SequenceEqual(["expandedPanel"]), "The context highlight opens Expanded Panel");
            Capture(contextWindow.ClientContent, Path.Combine(output, "pages-whats-new-4.9-" + language + (dark ? "-dark" : "-light") + ".png"));
        }
        finally { contextWindow.Close(); }
        // The two 4.10 highlights now lead to different settings pages.
        var quiet = await Query("4.9.0", current: "4.10.0"); var quietBody = Body(quiet);
        var quietWindow = new GuideWindow(ui, quietBody, quiet, dark) { ShowActivated = false, IsHitTestVisible = false };
        try
        {
            quietWindow.Show(); await Pump();
            var highlights = quiet.Releases.FirstOrDefault()?.Items ?? [];
            var titles = new[] { "whats_new.hide_island", "whats_new.task_alerts" };
            Check(quiet.Releases is [{ Version: "4.10.0" }] && highlights.Select(item => item.Title).SequenceEqual(titles.Select(ui.Text))
                && highlights.Select(item => item.Control).SequenceEqual(["openCollapseExpand", "openNotifications"])
                && titles.All(key => SelfAndDescendants(quietBody).OfType<TextBlock>().Any(text => text.IsVisible && text.Text == ui.Text(key))),
                "The 4.10 note shows its two localized highlights: " + string.Join(",", quiet.Releases.Select(release => release.Version)));
            var drawn = SelfAndDescendants(quietBody).OfType<IconGlyph>().Where(glyph => glyph.IsVisible && glyph.ActualWidth > 0).Select(glyph => glyph.Symbol).ToArray();
            Check(highlights.Select(item => item.Symbol).SequenceEqual(["rectangle.topthird.inset.filled", "bell.badge"])
                && highlights.All(item => IconGlyph.Has(item.Symbol) && drawn.Contains(item.Symbol)), "Each 4.10 highlight draws its own icon");
            int before = settingsActions.Count;
            Invoke(Find<Button>(quietBody, "guide.control.openCollapseExpand")); await Pump();
            Invoke(Find<Button>(quietBody, "guide.control.openNotifications")); await Pump();
            Check(settingsActions.Skip(before).SequenceEqual(["position", "notifications"]),
                "Hiding the island opens Position & Expand and pop-up alerts open Alerts & Notifications");
            Check(SelfAndDescendants(quietBody).OfType<FrameworkElement>().Count(value => AutomationProperties.GetAutomationId(value).StartsWith("guide.control.", StringComparison.Ordinal)) == 2,
                "Each highlight carries one link");
            Capture(quietWindow.ClientContent, Path.Combine(output, "pages-whats-new-4.10-" + language + (dark ? "-dark" : "-light") + ".png"));
        }
        finally { quietWindow.Close(); }
        // The 5.0 highlights lead to the new pages, and each link carries its page's name.
        var upgrade = await Query("4.11.0", current: "5.0.0"); var upgradeBody = Body(upgrade);
        var upgradeWindow = new GuideWindow(ui, upgradeBody, upgrade, dark) { ShowActivated = false, IsHitTestVisible = false };
        try
        {
            upgradeWindow.Show(); await Pump();
            var highlights = upgrade.Releases.FirstOrDefault()?.Items ?? [];
            var pages = new[] { ("openOverview", "overview", "main.pane.overview"), ("openStats", "stats", "main.pane.stats"), ("openQuota", "quota", "history.quota") };
            Check(upgrade.Releases is [{ Version: "5.0.0" }] && highlights.Select(item => item.Control).SequenceEqual(pages.Select(page => page.Item1)),
                "The 5.0 note shows its three highlights: " + string.Join(",", upgrade.Releases.Select(release => release.Version)));
            var drawn = SelfAndDescendants(upgradeBody).OfType<IconGlyph>().Where(glyph => glyph.IsVisible && glyph.ActualWidth > 0).Select(glyph => glyph.Symbol).ToArray();
            Check(highlights.All(item => IconGlyph.Has(item.Symbol) && drawn.Contains(item.Symbol)), "Each 5.0 highlight draws its page's icon");
            foreach (var (control, pane, name) in pages)
            {
                var link = Find<Button>(upgradeBody, "guide.control." + control);
                Check(AutomationProperties.GetName(link) == ui.Text(name) && SelfAndDescendants(link).OfType<TextBlock>().Any(text => text.IsVisible && text.Text == ui.Text(name)),
                    "The link to " + pane + " carries the page's name");
                Invoke(link); await Pump(); Check(settingsActions.Last() == pane, "The highlight opens " + pane);
            }
            Capture(upgradeWindow.ClientContent, Path.Combine(output, "pages-whats-new-5.0-" + language + (dark ? "-dark" : "-light") + ".png"));
        }
        finally { upgradeWindow.Close(); }
        string? copied = null;
        using var appearance = new AppearanceFixture();
        var sourceReady = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var settings = new SettingsWindow(ui, session, startup, true, dark, engine, sourceReady.Task, notifications: notifications, guideLinkLauncher: uri => { links.Add(uri); return true; }, guideCopyLink: value => copied = value, appearanceSource: appearance) { ShowActivated = false, IsHitTestVisible = false };
        settings.WelcomeRequested += () => welcomeActions++;
        try
        {
            settings.Show(); await Pump();
            await CheckCollapseExpand(settings, session, ui, appearance, sourceReady, output, dark);
            // Help & Updates is a remembered page; its tabs, links and Support write nothing more.
            Select(Find<RadioButton>(settings, "settings.pane.about")); await Until(() => session.Current.LastSettingsPane == "about" && Has(settings, "settings.about.help"));
            await session.WaitForChangesAsync(); int beforeReadOnly = saved; string beforeBytes = JsonSerializer.Serialize(session.Current);
            Select(Find<RadioButton>(settings, "settings.about.help")); await Until(() => Has(settings, "help.bar.picture")); await Pump();
            await CheckHelp(settings, ui, appearance, output, dark);
            Invoke(Find<Button>(settings, "help.quick.welcome")); await Pump(); Check(welcomeActions == 1, "Help reopens the welcome guide");
            foreach (string action in new[] { "manual", "issues" }) { Invoke(Find<Button>(settings, "guide.link." + action)); await Pump(); }
            settings.CapturePreview(Path.Combine(output, "pages-help-" + language + (dark ? "-dark" : "-light") + ".png"));
            Select(Find<RadioButton>(settings, "settings.pane.support")); await Until(() => Has(settings, "guide.link.star"));
            foreach (string action in new[] { "star", "feature", "bug", "donate" }) { var button = Find<Button>(settings, "guide.link." + action); Check(button.Focusable, "Support links remain keyboard reachable"); Invoke(button); await Pump(); }
            var copy = Find<Button>(settings, "support.copy"); Invoke(copy); await Pump();
            Check(copied == note.Links["repository"] && AutomationProperties.GetName(copy) == ui.Text("support.share.copied"), "Copy dispatches the public project URL and shows localized feedback without reading the clipboard");
            // The QQ group sits under the bug report: its number, a copy and its code on request.
            Check(note.QqGroup is { Length: > 0 } && SelfAndDescendants(settings).OfType<TextBlock>().Any(text => text.Text == ui.Text("support.qq.number").Replace("%@", note.QqGroup, StringComparison.Ordinal)),
                "Support shows the QQ group's number from the shared catalog");
            var qqCopy = Find<Button>(settings, "support.qq.copy"); Invoke(qqCopy); await Pump();
            Check(copied == note.QqGroup && qqCopy.Content!.ToString() == ui.Text("support.share.copied"), "Copy Number dispatches only the group number and confirms it");
            var support = SelfAndDescendants(settings).OfType<GuideContent>().Single(); Invoke(Find<Button>(settings, "support.qq.code")); await Pump();
            Check(support.QqCodePopup?.IsOpen == true && SelfAndDescendants(support.QqCodePopup.Child).OfType<Image>().Single().ActualWidth == 220
                && SelfAndDescendants(support.QqCodePopup.Child).OfType<TextBlock>().Any(text => text.Text == ui.Text("support.qq.hint")), "The packaged QQ group code opens only on request");
            Check(Find<Border>(support.QqCodePopup!.Child, "support.qq.panel").Focusable, "The QQ code card can take focus, so Escape reaches it");
            Escape(Find<Border>(support.QqCodePopup!.Child, "support.qq.panel")); await Pump();
            Check(!support.QqCodePopup.IsOpen && settings.IsVisible, "Escape closes the QQ code before the settings window");
            Invoke(Find<Button>(settings, "support.wechat")); await Pump();
            Check(support.SupportCodePopup?.IsOpen == true && SelfAndDescendants(support.SupportCodePopup.Child).OfType<Image>().Single().ActualWidth == 220, "The packaged WeChat QR code opens only on request");
            var qrPanel = Find<Border>(support.SupportCodePopup!.Child, "support.wechat.panel"); Escape(qrPanel); await Pump();
            Check(support.SupportCodePopup.IsOpen == false && settings.IsVisible, "Keyboard closes the QR layer while preserving Settings");
            Invoke(Find<Button>(settings, "support.wechat")); await Pump(); Escape(Find<Border>(support.SupportCodePopup.Child, "support.wechat.panel")); await Pump();
            Check(!support.SupportCodePopup.IsOpen && settings.IsVisible, "Escape belongs to the QR layer before the settings window");
            Check(saved == beforeReadOnly && JsonSerializer.Serialize(session.Current) == beforeBytes, "Help tabs, public links and Support never write any preferences");
            settings.CapturePreview(Path.Combine(output, "pages-support-" + language + (dark ? "-dark" : "-light") + ".png"));
            Select(Find<RadioButton>(settings, "settings.pane.about")); await Until(() => Has(settings, "settings.about.whatsNew"));
            // What's New: the newest version in full, every earlier one folded to a line of its highlights.
            Select(Find<RadioButton>(settings, "settings.about.whatsNew")); await Until(() => Has(settings, "guide.releaseNotes"));
            string Version(string value) => ui.Text("whats_new.version").Replace("%@", value, StringComparison.Ordinal);
            // Settings lists history up to the running build, so compare with the same request.
            var shown = await engine.QueryAsync<GuideCatalog>("guidePages", new { shell = new { guide = new GuideRequest(typeof(SettingsWindow).Assembly.GetName().Version!.ToString(3), null, 4, language, true, true, false, false) } }, TimeSpan.FromSeconds(3));
            Check(Has(settings, "settings.update.check"), "The release history includes the update card");
            Check(shown.History.Count > 1 && SelfAndDescendants(settings).OfType<TextBlock>().Any(text => text.Text == Version(shown.History[0].Version)), "What's New heads the newest note with its version");
            var folds = shown.History.Skip(1).Select(release => Find<Expander>(settings, "whats_new.release." + release.Version)).ToList();
            Check(SelfAndDescendants(settings).OfType<Expander>().Count(fold => AutomationProperties.GetAutomationId(fold).StartsWith("whats_new.release.", StringComparison.Ordinal)) == shown.History.Count - 1
                && folds.All(fold => !fold.IsExpanded && AutomationProperties.GetName(fold) == Version((string)fold.Header)
                && (string)fold.Tag == string.Join(" · ", shown.History.Single(release => release.Version == (string)fold.Header).Items.Select(item => item.Title))), "Earlier versions start folded to their highlights");
            {
                var item = shown.History[1].Items.First(value => value.Control != "openAtLogin"); folds[0].IsExpanded = true; await Pump(); settings.UpdateLayout();
                bool Shown() => SelfAndDescendants(folds[0]).OfType<TextBlock>().Any(text => text.Text == item.Detail && text.IsVisible);
                var info = Find<Button>(folds[0], "guide.info." + item.Title.GetHashCode().ToString("x"));
                Check(SelfAndDescendants(folds[0]).OfType<TextBlock>().Any(text => text.Text == item.Title && text.IsVisible) && !Shown(), "A highlight's explanation waits behind its info button");
                Invoke(info); await Pump(); settings.UpdateLayout();
                Check(Shown() && AutomationProperties.GetItemStatus(info) == ui.Text("main.info_shown"), "The info button opens the explanation in place");
                Invoke(info); await Pump(); Check(!Shown(), "The info button closes the explanation again");
                folds[0].IsExpanded = false; await Pump();
            }
            Invoke(Find<Button>(settings, "guide.releaseNotes")); await Pump();
            Check(session.Current.WhatsNewVersion == null, "Settings lists all release history without marking it seen");
            Check(links.Count == 8 && links.All(uri => uri.Scheme == "https"), "All eight requested public links dispatch once without page network access");
            await CheckTaskbarHighlight(settings, session, ui, await Query("4.10.0", current: "4.11.0"), output, dark);
            await CheckTaskbarHelp(settings, session, ui, appearance, output, dark);
            foreach (var (tab, button, destination) in new[] { ("collaboration", "help.collaboration.open_settings", "collaboration"),
                ("everyday", "help.use.move.button", "position"), ("everyday", "help.use.open.button", "position") })
            {
                await settings.NavigateAsync("help");
                await Until(() => Has(settings, "help.tab." + tab)); Select(Find<RadioButton>(settings, "help.tab." + tab)); await Pump();
                if (button == "help.use.open.button")
                {
                    appearance.Set(appearance.Current with { Animations = false }); await Pump();
                    var demo = Find<SampleSummary>(settings, "help.use.demo").Child as Canvas
                        ?? throw new InvalidOperationException("Expected the Everyday Use demo");
                    var ripple = demo.Children.OfType<System.Windows.Shapes.Ellipse>().Single();
                    Find<Button>(settings, "help.use.step.1").RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                    foreach (string mode in new[] { "hover", "click" })
                    {
                        await session.ChangeAsync(p => p with { IslandExpandMode = mode });
                        string suffix = mode == "click" ? ".click" : "";
                        string caption = ui.Text("help.use.caption.1" + suffix);
                        bool Shows(string text) => SelfAndDescendants(settings).OfType<TextBlock>().Any(t => t.IsVisible && t.Text == text);
                        await PresentationWait.UntilAsync(() => Shows(ui.Text("help.use.open_detail" + suffix)) && Shows(caption)
                            && AutomationProperties.GetName(Find<Button>(settings, "help.use.dot.1")).Contains(caption)
                            && (ripple.Opacity > 0) == (mode == "click"), "Open Help must follow the current expand mode");
                    }
                }
                Invoke(Find<Button>(settings, button));
                await Until(() => session.Current.LastSettingsPane == destination);
            }
            // Settings refuses to close while a page change is still saving, and LastSettingsPane
            // changes just before that save finishes. The editors come back once it has.
            var expand = Find<RadioButton>(settings, "settings.position.expand.click");
            await PresentationWait.UntilAsync(() => expand.IsVisible && expand.IsEnabled, "Position & Expand must accept input before Escape");
            UIElement escapeTarget = settings;
            if (PresentationInput.Background)
            {
                FocusManager.SetFocusedElement(settings, expand);
                Check(FocusManager.GetFocusedElement(settings) == expand, "The expand choice must have logical focus before Escape");
                escapeTarget = expand;
            }
            var closingPreview = Descendants(settings).OfType<CollapseExpandPreview>().Single();
            appearance.Set(appearance.Current with { Animations = true }); await Until(() => closingPreview.Running);
            Escape(escapeTarget); Check(!settings.IsVisible && !closingPreview.Running, "Escape closes Settings and stops the preview");
        }
        finally { sourceReady.TrySetResult(); settings.AllowClose = true; settings.Close(); }
        Console.WriteLine("PASS guide pages " + language + (dark ? "-dark" : "-light") + ": welcome, history, read-only help/support, links, keyboard and UIA");
    }
    private static async Task CheckTaskbarHighlight(SettingsWindow settings, PreferencesSession session, UiText ui, GuideCatalog plan, string output, bool dark)
    {
        var items = plan.Releases.Single().Items;
        Check(plan.Releases[0].Version == "4.11.0" && items.Select(i => i.Control).SequenceEqual(["useMenuBar", "openCollapsedBar", "openNotifications"])
            && items.Select(i => i.Symbol).SequenceEqual(["menubar.rectangle", "chart.pie", "bell.badge"])
            && items.Select(i => i.Title).SequenceEqual(new[] { "whats_new.menu_bar_windows", "whats_new.quota_components", "whats_new.alert_sound" }.Select(ui.Text))
            && items[0].Detail == ui.Text("whats_new.menu_bar_windows_detail"), "The engine supplies all three Windows highlights in order");
        async Task<GuideContent> History()
        {
            if (session.Current.LastSettingsPane != "about") await settings.NavigateAsync("whatsNew");
            await Until(() => Has(settings, "guide.releaseNotes"));
            var page = Descendants(settings).OfType<GuideContent>().Single();
            // On later builds 4.11.0 will sit under Earlier Versions.
            if (Has(page, "whats_new.release.4.11.0")) Find<Expander>(page, "whats_new.release.4.11.0").IsExpanded = true;
            await Pump(); settings.UpdateLayout();
            return page;
        }
        static Button Control(GuideContent page, string name) => Descendants(page).OfType<Button>().Single(button =>
            button.IsVisible && AutomationProperties.GetAutomationId(button) == "guide.control." + name);
        void CheckAction(Button button, string key, string? title = null, bool enabled = true)
        {
            bool link = title != null;
            string label = ui.Text(key);
            string name = title == null ? label : ui.Text("whats_new.open_settings_label").Replace("%@", title, StringComparison.Ordinal);
            Check(button.IsEnabled == enabled && button.Focusable == enabled, $"Expected {key} to be enabled and focusable only when available");
            Check(button.IsVisible && AutomationProperties.GetName(button) == name
                && Descendants(button).OfType<TextBlock>().Any(text => text.IsVisible && text.Text == label)
                && ReferenceEquals(button.Style, button.FindResource("SettingsLink")) == link
                && Descendants(button).OfType<IconGlyph>().Any(icon => icon.IsVisible && icon.Symbol == "chevron.right") == link,
                "The highlighted action has its visible label, accessible name and button or link style for " + key);
            if (!enabled) AccessibilityChecks.RejectDisabled(button);
        }
        var history = await History();
        var item = items[0];
        string? destination = null;
        var note = new GuideContent(ui, session, new Startup(), plan, pane => destination = pane, () => { });
        var window = new GuideWindow(ui, note, plan, dark) { ShowActivated = false, IsHitTestVisible = false };
        try
        {
            window.Show(); await Pump();
            var fromNote = Control(note, "useMenuBar");
            var fromHistory = Control(history, "useMenuBar");
            void CheckLabels(bool taskbar)
            {
                window.UpdateLayout(); settings.UpdateLayout();
                CheckAction(fromNote, "windows.whats_new.use_taskbar", enabled: !taskbar);
                CheckAction(fromHistory, "whats_new.open_settings", item.Title);
                var title = Descendants(note).OfType<TextBlock>().Single(text => text.Text == item.Title);
                var info = Find<Button>(note, "guide.info." + item.Title.GetHashCode().ToString("x"));
                Check(title.ActualHeight < 2 * title.FontSize && info.TranslatePoint(new Point(), note).X >= title.TranslatePoint(new Point(title.ActualWidth, 0), note).X,
                    "The Taskbar title and its info button stay on the same line in both modes");
            }
            async Task CheckHistoryPosition(bool taskbar)
            {
                Invoke(fromHistory);
                await Until(() => session.Current.LastSettingsPane == "position" && Has(settings, "settings.position.taskbar"));
                Check(session.Current.TaskbarMode == taskbar && session.Current.SelectedLayoutTab == "expandedPanel",
                    "History opens Position & Expand without changing the mode or Layout tab");
            }
            CheckLabels(false);
            Capture(window.ClientContent, Path.Combine(output, $"pages-whats-new-4.11-{ui.Language}-{(dark ? "dark" : "light")}.png"));
            foreach (var page in new[] { note, history })
            {
                var words = SelfAndDescendants(page).OfType<TextBlock>().ToArray();
                var detail = words.Single(text => text.Text == item.Detail);
                var drawn = Descendants(page).OfType<IconGlyph>().Where(icon => icon.IsVisible && icon.ActualWidth > 0).Select(icon => icon.Symbol).ToHashSet();
                Check(items.All(i => IconGlyph.Has(i.Symbol) && drawn.Contains(i.Symbol) && words.Any(text => text.IsVisible && text.Text == i.Title))
                    && !detail.IsVisible, "The note and history show all three titles and glyphs with the Taskbar detail closed");
                foreach (var link in items.Skip(1)) CheckAction(Control(page, link.Control!), "whats_new.open_settings", link.Title);
                Invoke(Find<Button>(page, "guide.info." + item.Title.GetHashCode().ToString("x"))); await Pump();
                Check(detail.IsVisible, "The info button reveals the localized Taskbar explanation");
            }
            await session.ChangeAsync(p => p with { SettingsLayoutTab = "expandedPanel" });
            var before = session.Current;
            Invoke(fromNote); await Until(() => session.Current.TaskbarMode && !fromNote.IsEnabled);
            Check(window.IsVisible && destination == null && session.Current == (before with { TaskbarMode = true }),
                "Show in Taskbar changes only the mode and leaves the note open");
            CheckLabels(true);
            Capture(window.ClientContent, Path.Combine(output, $"pages-whats-new-4.11-taskbar-{ui.Language}-{(dark ? "dark" : "light")}.png"));
            foreach (var (control, pane) in new[] { ("openCollapsedBar", "collapsedBar"), ("openNotifications", "notifications") })
            {
                destination = null;
                Invoke(Control(note, control)); await Pump();
                Check(destination == pane, "The update note opens " + pane + " for " + control);
            }
            await session.ChangeAsync(p => p with { TaskbarMode = false });
            CheckLabels(false);
            await CheckHistoryPosition(false);
            Invoke(Control(await History(), "openNotifications"));
            await Until(() => session.Current.LastSettingsPane == "notifications" && Has(settings, "settings.reminders.alertSound"));
            Invoke(Control(await History(), "openCollapsedBar"));
            await Until(() => session.Current.LastSettingsPane == "layout" && session.Current.SelectedLayoutTab == "collapsedBar");
            fromHistory = Control(await History(), "useMenuBar");
            await session.ChangeAsync(p => p with { TaskbarMode = true, SettingsLayoutTab = "expandedPanel" });
            await Pump();
            CheckLabels(true);
            await CheckHistoryPosition(true);
            await session.ChangeAsync(_ => before);
        }
        finally { window.Close(); }
    }
    private static async Task CheckTaskbarLayout(SettingsWindow settings, PreferencesSession session, UiText ui)
    {
        await Until(() => session.Current.LastSettingsPane == "layout" && session.Current.SelectedLayoutTab == "collapsedBar"
            && Has(settings, "settings.layout.tab.collapsedBar"));
        var tab = Find<RadioButton>(settings, "settings.layout.tab.collapsedBar");
        Check(tab.IsChecked == true && Equals(tab.Content, ui.Text("windows.taskbar"))
            && Find<TextBlock>(settings, "settings.subtitle").Text == ui.Text("windows.taskbar_layout_subtitle"),
            "Customize opens Taskbar in Layout even when Expanded Panel was last selected");
    }
    private static async Task CheckCollapseExpand(SettingsWindow window, PreferencesSession session, UiText ui, AppearanceFixture appearance,
        TaskCompletionSource sourceReady, string output, bool dark)
    {
        await window.NavigateAsync("position"); await Pump();
        var preview = Find<CollapseExpandPreview>(window, "settings.position.preview");
        var card = Find<Border>(window, "settings.position.collapseExpand");
        var fullscreen = Find<CheckBox>(window, "settings.position.fullscreen");
        var subtitle = Find<TextBlock>(window, "settings.subtitle");
        var scroller = Find<ScrollViewer>(window, "settings.content");
        var corner = preview.TranslatePoint(new Point(), window);
        var cardCorner = card.TranslatePoint(new Point(), window);
        Check(subtitle.Text == ui.Text("windows.position_subtitle") && card.IsVisible && preview.IsVisible
            && subtitle.TranslatePoint(new Point(0, subtitle.ActualHeight), window).Y <= fullscreen.TranslatePoint(new Point(), window).Y
            && fullscreen.TranslatePoint(new Point(0, fullscreen.ActualHeight), window).Y < cardCorner.Y
            && Math.Abs(corner.Y - cardCorner.Y - card.ActualHeight - 22) < .5,
            "Position & Expand puts the island card after Full Screen and the preview 22 points below the card");
        Check(Math.Abs(cardCorner.X - corner.X) < .5 && Math.Abs(card.ActualWidth - preview.ActualWidth) < .5
            && Math.Abs(preview.ActualHeight - preview.ActualWidth * 190 / 640) < .5, "The preview scales uniformly across the card width");
        scroller.ScrollToBottom(); await Pump();
        Check(Math.Abs(window.ClientContent.ActualWidth - SettingsWindow.DefaultWidth) < .5
            && Math.Abs(window.ClientContent.ActualHeight - SettingsWindow.DefaultHeight) < .5
            && card.TranslatePoint(new Point(), scroller).Y >= 0
            && preview.TranslatePoint(new Point(0, preview.ActualHeight), scroller).Y <= scroller.ViewportHeight + .5,
            "The card and full preview fit together at the bottom of the default window");

        await Until(() => preview.Running);
        appearance.Set(appearance.Current with { Animations = false }); await Pump();
        await session.ChangeAsync(p => p with { DisplayMode = "notch", IslandHideMode = "idle", IslandAlertPopups = true,
            IslandAppearance = dark ? "liquidGlass" : "liquidGlassLight" });
        var island = Descendants(preview).OfType<Grid>().Single(grid => grid.Name == "PreviewIsland");
        MotionBounds Drawn() => new(Canvas.GetLeft(island), Canvas.GetTop(island), island.ActualWidth, island.ActualHeight);
        var bar = new MotionBounds(170, 0, 300, 32);
        string directory = Path.Combine(AppContext.BaseDirectory, "Engine");
        var line = new NativeLayout(directory).HiddenFrame(bar, edge: null, feedback: false)!.Value;
        window.UpdateLayout();
        Check(!preview.Running && Drawn() == line && !Descendants(island).OfType<TaskAlertView>().Any(),
            "Before the requested alert arrives, reduced motion shows the idle line");
        sourceReady.SetResult();
        using var motion = new NativeMotion(directory, bar);
        var settled = new MotionBounds((640 - motion.AlertWidth) / 2, 0, motion.AlertWidth, motion.AlertHeight);
        await PresentationWait.UntilAsync(() => Drawn() == settled && Descendants(island).OfType<TaskAlertView>().Any(view => view.IsVisible),
            "Reduced motion must show the settled sample alert");
        var view = Descendants(island).OfType<TaskAlertView>().Single();
        var header = Descendants(island).OfType<Grid>().Single(grid => grid.Name == "PreviewHeader");
        Check(!header.IsVisible && island.Clip.FillContains(new Point(1, 1)), "The attached alert has flat top corners and hides the bar header");
        var peer = UIElementAutomationPeer.CreatePeerForElement(preview);
        Check(!preview.Running && view.Alert.Name == ui.Text("demo.review_notes")
            && Descendants(view).OfType<TextBlock>().Any(label => label.Text == view.Alert.Name && label.IsVisible),
            "The static alert draws the localized task");
        Check(!peer.IsControlElement() && !peer.IsContentElement() && peer.GetChildren() is not { Count: > 0 },
            "The decorative preview exposes neither a UIA control nor the task underneath it");
        window.CapturePreview(Path.Combine(output, $"pages-collapse-expand-preview-{ui.Language}-{(dark ? "dark" : "light")}.png"));

        await session.ChangeAsync(p => p with { IslandAlertPopups = false }); await Pump();
        Check(!preview.Running && Drawn() == line && !Descendants(island).OfType<TaskAlertView>().Any()
            && !island.Clip.FillContains(new Point(.2, .2)) && island.Clip.FillContains(new Point(line.Width / 2, line.Height / 2)),
            "With pop-ups off, the idle island rests at Core's thin line with rounded ends like the island's");
        await session.ChangeAsync(p => p with { DisplayMode = "floating", IslandPlacement = new(IslandEdge.Free, .5, .5) });
        window.UpdateLayout();
        Check(Drawn() == bar && !island.Clip.FillContains(new Point(1, 1)), "A freely placed idle island shows the bar with rounded top corners");
        var marks = header.Children.OfType<Border>().ToArray();
        Check(header.IsVisible && header.Opacity == 1 && header.ActualWidth == bar.Width && header.ActualHeight == bar.Height
            && marks is [{ Width: 26, Height: 5, Opacity: .55 }, { Width: 34, Height: 5, Opacity: .38 }]
            && marks.All(mark => ((SolidColorBrush)mark.Background).Color == (dark ? Colors.White : Colors.Black)),
            "The resting bar shows both capsules in the material's overlay ink");
        appearance.Set(appearance.Current with { Animations = true }); await Until(() => preview.Running);
        await session.ChangeAsync(p => p with { TaskbarMode = true }); await Pump();
        Check(!card.IsVisible && !preview.IsVisible && !preview.Running, "Taskbar hides the island section and stops its preview");
        await session.ChangeAsync(p => p with { TaskbarMode = false }); await Until(() => preview.Running);
        Check(card.IsVisible && preview.IsVisible, "Returning to the island resumes the same preview");
        window.Hide(); await Pump(); Check(!preview.Running, "Hiding Settings stops the preview");
        window.Show(); await Until(() => preview.Running);
        window.WindowState = WindowState.Minimized; await Pump(); Check(!preview.Running, "Minimizing Settings stops the preview");
        window.WindowState = WindowState.Normal; await Until(() => preview.Running);
        await PresentationWait.UntilAsync(() => Drawn().Height > 150, "The panel must still open with alerts off");
        var panel = Descendants(island).OfType<Viewbox>().Single();
        var shades = new[] { "codex", "claude" }.Select(provider => ((SolidColorBrush)PacerPalette.ProviderShade(provider, !dark)).Color).ToArray();
        var pieces = Descendants(panel).OfType<Border>().ToArray();
        Check(pieces.Where(piece => piece.Width == 10).Select(piece => ((SolidColorBrush)piece.Background).Color).SequenceEqual(shades)
            && Descendants(panel).OfType<System.Windows.Shapes.Path>().Select(ring => ((SolidColorBrush)ring.Stroke).Color).SequenceEqual(shades)
            && pieces.Where(piece => piece.Width is 42 or 28).All(piece => ((SolidColorBrush)piece.Background).Color.R == (dark ? 255 : 0)),
            "The panel draws its rows and rings in the material's capsule and provider colors");
        await window.NavigateAsync("general"); await Pump();
        Check(!preview.Running && !Descendants(window).OfType<CollapseExpandPreview>().Any(), "Leaving Position & Expand retires its preview");
    }
    private static async Task CheckHelp(SettingsWindow window, UiText ui, AppearanceFixture appearance, string output, bool dark)
    {
        var body = SelfAndDescendants(window).OfType<GuideContent>().Single();
        var card = Find<Border>(body, "help.card");
        var scroller = Find<ScrollViewer>(window, "settings.content");
        var picture = Find<SampleSummary>(card, "help.bar.picture");
        string selected = ui.Text("main.panel.selected");
        bool Picked(string id) => AutomationProperties.GetItemStatus(Find<Button>(body, id)) == selected;
        void Click(string id) => Find<Button>(body, id).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        void Tab(string tab) => Select(Find<RadioButton>(body, "help.tab." + tab));
        Check(Math.Abs(window.ClientContent.ActualWidth - SettingsWindow.DefaultWidth) < 0.5
            && Math.Abs(window.ClientContent.ActualHeight - SettingsWindow.DefaultHeight) < 0.5, "Measure Help at the default client size");
        Check(Find<RadioButton>(body, "help.tab.bar").IsChecked == true && !Has(window, "settings.update.check"), "Help opens on Reading the Bar");
        Check(new[] { "help.quick.welcome", "guide.link.manual", "guide.link.issues" }.All(id => Find<Button>(body, id).Focusable
            && AutomationProperties.GetHelpText(Find<Button>(body, id)).Length > 0), "The quick tiles name their destinations");
        Check(new[] { "guide.link.manual", "guide.link.issues" }.All(id => SelfAndDescendants(Find<Button>(body, id)).OfType<IconGlyph>()
            .Any(icon => icon.Symbol == "arrow.up.right")), "Both external links show the arrow");
        var badges = SelfAndDescendants(picture).OfType<ActivityBadge>().ToArray();
        var warning = SelfAndDescendants(picture).OfType<WarningMark>().Single();
        Check(badges.Length == 2 && badges.All(b => b.CoreText == "2" && b.RingMode == "average") && !warning.IsVisible,
            "The bar and its lens show the two-task average");
        Check(body.CarouselRunning, "The bar cycles while visible");
        window.Hide(); await Pump(); Check(!body.CarouselRunning, "Hiding Settings stops the bar");
        window.Show(); await Pump();
        await Until(() => Picked("help.legend.tasks") || Picked("help.legend.needs_you"));
        Click("help.pin.needs_you"); await Pump();
        Check(!body.CarouselRunning && Picked("help.legend.needs_you") && badges.All(b =>
            SelfAndDescendants(b).OfType<Border>().Any(border => Equals(border.Background, PacerPalette.Attention))),
            "Picking a pin stops the cycle and turns both badges amber");
        Click("help.legend.ended"); await Pump();
        Check(badges.All(b => b.CoreIsSolid && SelfAndDescendants(b).OfType<IconGlyph>().Any(icon => icon.Symbol == "checkmark")) && !warning.IsVisible,
            "Ended replaces both counts with the completion mark");
        Click("help.legend.warning"); await Pump();
        Check(warning.IsVisible && badges.All(b => b.RingMode == "average"), "Warnings alone shows the five-hour mark");
        // A fade that starts mid-way ends within rounding of its target, not exactly on it.
        Click("help.legend.quota"); await Pump(); await Until(() => Math.Abs(badges[0].Opacity - 0.2) < 1e-9);
        Check(!warning.IsVisible && !body.CarouselRunning, "The faded badge stays dim and the warning disappears");

        Tab("task");
        var outgoing = SelfAndDescendants(card).OfType<DecorativeImage>().Single();
        var layers = (Grid)outgoing.Parent; var incoming = layers.Children.OfType<StackPanel>().Single();
        Check(incoming.Opacity == 0 && !outgoing.IsHitTestVisible, "The new pane waits while the old one fades");
        await Until(() => incoming.Opacity == 1 && !layers.Children.Contains(outgoing));
        Check(outgoing.Opacity == 0, "The outgoing picture holds zero opacity at the end of the fade");
        appearance.Set(appearance.Current with { Animations = false }); await Pump();
        double height = card.ActualHeight;
        foreach (string tab in new[] { "bar", "task", "everyday", "collaboration", "bar" })
        {
            Tab(tab); await Pump(); window.UpdateLayout();
            var choice = Find<RadioButton>(body, "help.tab." + tab);
            var peer = UIElementAutomationPeer.CreatePeerForElement(choice);
            Check(peer.GetName() == ui.Text("help.tab." + tab) && peer.GetPattern(PatternInterface.SelectionItem) is ISelectionItemProvider { IsSelected: true },
                "Each Help tab exposes its localized name and selection");
            Check(!Has(card, "help.bar.taskbar") && !Has(card, "help.use.icons.button") && !Descendants(card).OfType<TaskbarIconFace>().Any(),
                "Island Help keeps only the island examples");
            if (tab == "bar")
                Check(Descendants(card).OfType<Viewbox>().Any(view => view.Height == 180 && Has(view, "help.bar.picture")),
                    "The island diagram uses the full 180-point picture height");
            Check(scroller.ScrollableHeight <= 0.5 && scroller.ComputedVerticalScrollBarVisibility != Visibility.Visible,
                $"{ui.Language} {tab} exceeds the default window by {scroller.ScrollableHeight} points");
            Check(card.ActualHeight >= height - 0.5, "The card keeps the tallest visited pane"); height = card.ActualHeight;
            Check(!body.CarouselRunning, "Static guide pages have no carousel");
            window.CapturePreview(Path.Combine(output, $"pages-help-{tab}-{ui.Language}-{(dark ? "dark" : "light")}.png"));
            if (tab == "task")
            {
                var sample = Find<SampleSummary>(body, "welcome.task.sample");
                Check(sample.Padding.Top == 16 && sample.Padding.Bottom == 16 && sample.Child is TaskRow { LayoutTransform: ScaleTransform { ScaleX: 1.4, ScaleY: 1.4 } },
                    "Reading a Task uses the compact size of the shared task picture");
                Click("welcome.pin.Speed");
                Check(body.GuideFocus == TaskGuidePart.Speed, "The task picture and legend share a selection");
            }
            if (tab == "everyday")
            {
                var sample = Find<SampleSummary>(body, "help.use.demo");
                var ended = SelfAndDescendants(sample).OfType<TaskRow>().Single(row => ((TaskRowState)row.DataContext).Value.Id == "help-ended");
                var demoBadge = SelfAndDescendants(sample).OfType<ActivityBadge>().Single();
                foreach (int step in new[] { 3, 1, 4, 2 })
                {
                    Click((step % 2 == 0 ? "help.use.dot." : "help.use.step.") + step);
                    string suffix = step == 1 && body.Preferences.IslandExpandMode == "click" ? ".click" : "";
                    Check(Picked("help.use.step." + step) && Picked("help.use.dot." + step)
                        && SelfAndDescendants(body).OfType<TextBlock>().Any(label => label.Text == ui.Text("help.use.caption." + step + suffix))
                        && ended.Opacity == (step >= 3 ? 0 : 1) && demoBadge.HasEndingMarker == (step < 3), "Step jumps update the caption, frame and badge");
                }
                appearance.Set(appearance.Current with { Animations = true }); await Pump();
                Check(body.CarouselRunning, "Everyday Use resumes at the chosen step");
                Click("help.use.step.4"); await Until(() => Picked("help.use.step.1"));
                window.Hide(); await Pump(); Check(!body.CarouselRunning, "The hidden everyday demo stops");
                window.Show(); await Pump(); Check(body.CarouselRunning, "The visible everyday demo resumes");
                appearance.Set(appearance.Current with { Animations = false }); await Pump();
            }
            if (tab == "collaboration")
            {
                var intro = SelfAndDescendants(body).OfType<CollaborationIntro>().Single();
                Check(!intro.Demo.Playing && intro.Finish == null && intro.Ticks.All(tick => !tick) && intro.TurnOnButton == null
                    && !Has(body, "settings.collaboration.intro.close") && !SelfAndDescendants(intro).OfType<TextBlock>().Any(label => label.Text == ui.Text("collab.intro.title")),
                    "The static collaboration guide omits the title and setup controls");
                Check(intro.PhraseButtons.Count() == 2 && intro.Demo.Caption.Length > 0
                    && SelfAndDescendants(intro).OfType<TextBlock>().Any(label => label.Inlines.OfType<Run>().Any(run => run.Text == "/pacer:codex"))
                    && Enumerable.Range(1, 5).All(step => Has(body, "collaboration.intro.demo.step." + step)), "Collaboration keeps the demo, phrases and command");
                appearance.Set(appearance.Current with { Animations = true }); await Pump(); Check(intro.Demo.Playing, "Collaboration resumes");
                window.Hide(); await Pump(); Check(!intro.Demo.Playing, "Hidden collaboration stops"); window.Show(); await Pump();
                appearance.Set(appearance.Current with { Animations = false }); await Pump();
            }
        }
        double defaultHeight = window.Height;
        window.Height = window.MinHeight; await Pump(); window.UpdateLayout();
        Check(scroller.ScrollableHeight > 0, "The same content can scroll at the minimum height");
        window.Height = defaultHeight; await Pump(); window.UpdateLayout();
        Check(scroller.ScrollableHeight <= 0.5, "Returning to the default height fits the card again");
        foreach (bool contrast in new[] { true, false })
        {
            appearance.Set(appearance.Current with { HighContrast = contrast, Animations = true }); await Pump();
            var background = ((SolidColorBrush)window.Resources["SettingsBackground"]).Color;
            foreach (string tab in new[] { "bar", "task", "everyday", "collaboration" })
            {
                var choice = Find<RadioButton>(body, "help.tab." + tab);
                var label = SelfAndDescendants(choice).OfType<TextBlock>().Single(text => text.Text == AutomationProperties.GetName(choice));
                Check(label.Foreground is SolidColorBrush ink && Contrast(ink.Color, background) >= 4.5, "Tab names stay legible when contrast changes");
            }
            Check(!body.CarouselRunning, "A picked bar part stays selected across tab and motion changes");
        }
    }
    private static async Task CheckTaskbarHelp(SettingsWindow window, PreferencesSession session, UiText ui, AppearanceFixture appearance,
        string output, bool dark)
    {
        var before = session.Current;
        appearance.Set(appearance.Current with { Animations = false });
        await session.ChangeAsync(p => p with { IslandExpandMode = "hover", SettingsLayoutTab = "expandedPanel" });
        await window.NavigateAsync("help");
        await Until(() => Has(window, "help.bar.picture")); await Pump();
        var body = Descendants(window).OfType<GuideContent>().Single();
        var card = Find<Border>(body, "help.card");
        var scroller = Find<ScrollViewer>(window, "settings.content");
        bool Shows(string key) => Descendants(card).OfType<TextBlock>().Any(text => text.IsVisible && text.Text == ui.Text(key));
        void Click(string id) => Find<Button>(body, id).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        TaskbarIconFace[] Icons(DependencyObject root) => Descendants(root).OfType<TaskbarIconFace>().Where(icon => icon.IsVisible).ToArray();
        async Task SetMode(bool taskbar)
        {
            await session.ChangeAsync(p => p with { TaskbarMode = taskbar });
            await Pump(); window.UpdateLayout();
        }
        void CheckFit(string tab)
        {
            window.UpdateLayout();
            Check(Find<RadioButton>(body, "help.tab." + tab).IsChecked == true && !body.CarouselRunning
                && scroller.ScrollableHeight <= 0.5 && scroller.ComputedVerticalScrollBarVisibility != Visibility.Visible,
                $"{ui.Language} Taskbar Help stays on {tab} and fits the default window");
            window.CapturePreview(Path.Combine(output, $"pages-help-taskbar-{tab}-{ui.Language}-{(dark ? "dark" : "light")}.png"));
        }

        await SetMode(true);
        var intro = Find<TextBlock>(card, "help.bar.taskbar");
        Check(!Has(card, "help.bar.picture") && intro.IsVisible && intro.Text == ui.Text("windows.help.bar.taskbar")
            && intro.Foreground is SolidColorBrush ink && card.Background is SolidColorBrush paper && Contrast(ink.Color, paper.Color) >= 4.5
            && new[] { "layout.icons.separate", "windows.taskbar_icons_separate_detail", "layout.icons.single", "layout.icons.single_detail",
                "windows.help.bar.speed_detail", "windows.help.bar.warning_detail" }.All(Shows),
            "Reading the Bar replaces the island with localized Taskbar examples and legend details");
        var separate = Find<Border>(card, "help.bar.separate");
        var single = Find<Border>(card, "help.bar.single");
        var pair = Icons(separate);
        var first = Icons(single).Single();
        Check(separate.TranslatePoint(new Point(separate.ActualWidth, 0), card).X < single.TranslatePoint(new Point(), card).X
            && pair is [{ Badge.CoreText: "2", WarningDot.Opacity: 1 }, { Badge: null, WarningDot: null }]
            && Descendants(pair[1]).OfType<CompactQuotaGlyph>().Single().RingCount == 1
            && first is { Badge.CoreText: "2", WarningDot.Opacity: 1 }
            && !Descendants(card).OfType<WarningMark>().Any() && !Descendants(card).OfType<TextBlock>().Any(t => t.Text.Contains("t/s")),
            "Both strips put a dot only on the first icon and only Separate Icons adds the quota ring");
        CheckFit("bar");
        var badges = new[] { pair[0], first };
        Click("help.legend.needs_you");
        Check(badges.All(icon => icon.Badge is { ShowsHalo: true, Opacity: 1 }) && pair[1].Opacity < 1,
            "Needs You lights both activity badges");
        Click("help.legend.ended");
        Check(badges.All(icon => icon.Badge!.CoreIsSolid), "Ended shows the completion mark in both modes");
        Click("help.legend.warning");
        Check(badges.All(icon => icon.WarningDot!.Opacity == 1 && icon.Badge!.Opacity < 1) && pair[1].Opacity < 1,
            "Warnings lights only the two first-icon dots");
        Click("help.legend.speed");
        Check(badges.All(icon => icon.WarningDot!.Opacity < 1 && icon.Badge!.Opacity < 1) && pair[1].Opacity < 1,
            "Speed has no taskbar face");
        Click("help.legend.quota"); await Pump();
        Check(pair[1].Opacity == 1 && pair[0].Badge!.Opacity < 1 && Descendants(Icons(single).Single()).OfType<CompactQuotaGlyph>().Any(),
            "Quota lights the separate ring and replaces the busy badge in One Icon");
        await SetMode(false);
        Check(Has(card, "help.bar.picture") && !Has(card, "help.bar.taskbar") && Has(card, "help.pin.quota"),
            "Returning to the island restores the picture and pins on the open tab");

        Select(Find<RadioButton>(body, "help.tab.everyday")); await Pump();
        Check(Has(card, "help.use.open.button") && Has(card, "help.use.move.button") && Shows("help.use.caption.1"),
            "The island still offers opening and placement settings");
        await SetMode(true);
        var demo = Find<SampleSummary>(card, "help.use.demo");
        var customize = Find<Button>(card, "help.use.icons.button");
        Check(!Has(card, "help.use.open.button") && !Has(card, "help.use.move.button") && !Shows("help.use.move")
            && new[] { "windows.help.use.taskbar", "windows.help.use.taskbar_detail", "help.use.icons", "help.use.icons_detail", "help.use.caption.1.click" }.All(Shows)
            && Equals(customize.Content, ui.Text("windows.whats_new.customize_taskbar"))
            && Icons(demo).Length == 2 && demo.Child is Canvas scene && !scene.Children.OfType<System.Windows.Shapes.Line>().Any()
            && scene.Children.OfType<System.Windows.Shapes.Ellipse>().Single().Opacity > 0,
            "Even with hover expansion saved, Taskbar opens with a click and replaces the drag lesson with Layout");
        var activity = Icons(demo)[0];
        var anchor = activity.TranslatePoint(new Point(), demo);
        Click("help.use.step.4"); await Pump();
        Check(Shows("help.use.caption.icons") && AutomationProperties.GetName(Find<Button>(card, "help.use.dot.4")).Contains(ui.Text("help.use.caption.icons"))
            && Icons(demo).Single() == activity && activity.TranslatePoint(new Point(), demo) == anchor,
            "The fourth step switches to One Icon without dragging the badge");
        CheckFit("everyday");
        Click("help.use.dot.1"); await Pump();
        Check(Icons(demo).Length == 2 && Shows("help.use.caption.1.click"), "The first step restores Separate Icons");
        await SetMode(false);
        Check(Has(card, "help.use.open.button") && Has(card, "help.use.move.button") && !Has(card, "help.use.icons.button")
            && Shows("help.use.caption.1"), "Leaving Taskbar restores the live island steps");
        await SetMode(true);
        Invoke(Find<Button>(card, "help.use.icons.button"));
        await CheckTaskbarLayout(window, session, ui);
        await session.ChangeAsync(_ => before);
    }
    private static double Contrast(Color first, Color second)
    {
        static double Channel(byte value) { double normalized = value / 255.0; return normalized <= 0.04045 ? normalized / 12.92 : Math.Pow((normalized + 0.055) / 1.055, 2.4); }
        static double Luminance(Color value) => 0.2126 * Channel(value.R) + 0.7152 * Channel(value.G) + 0.0722 * Channel(value.B);
        double a = Luminance(first), b = Luminance(second); return (Math.Max(a, b) + 0.05) / (Math.Min(a, b) + 0.05);
    }
    private static async Task Pump() { await Dispatcher.Yield(DispatcherPriority.ContextIdle); }
    private static void Capture(FrameworkElement value, string file)
    {
        value.UpdateLayout(); var bitmap = new RenderTargetBitmap((int)Math.Ceiling(value.ActualWidth), (int)Math.Ceiling(value.ActualHeight), 96, 96, PixelFormats.Pbgra32); bitmap.Render(value);
        var encoder = new PngBitmapEncoder(); encoder.Frames.Add(BitmapFrame.Create(bitmap)); using var stream = File.Create(file); encoder.Save(stream);
    }
    private static bool Has(DependencyObject root, string id) => SelfAndDescendants(root).OfType<FrameworkElement>().Any(value => AutomationProperties.GetAutomationId(value) == id);
    private static T Find<T>(DependencyObject root, string id) where T : FrameworkElement => SelfAndDescendants(root).OfType<T>().Single(value => AutomationProperties.GetAutomationId(value) == id);
    private static void Invoke(Button value) => ((IInvokeProvider)new ButtonAutomationPeer(value).GetPattern(PatternInterface.Invoke)).Invoke();
    private static void Toggle(CheckBox value) => ((IToggleProvider)new CheckBoxAutomationPeer(value).GetPattern(PatternInterface.Toggle)).Toggle();
    private static void Select(RadioButton value) => ((ISelectionItemProvider)new RadioButtonAutomationPeer(value).GetPattern(PatternInterface.SelectionItem)).Select();
    private static void Space(Button value)
    {
        if (PresentationInput.Background) { Invoke(value); return; }
        var source = PresentationSource.FromVisual(value); value.Focus();
        foreach (bool down in new[] { true, false }) value.RaiseEvent(new KeyEventArgs(Keyboard.PrimaryDevice, source, 0, Key.Space) { RoutedEvent = down ? Keyboard.KeyDownEvent : Keyboard.KeyUpEvent });
    }
    private static void Escape(UIElement value) => PresentationInput.KeyDown(value, Key.Escape);
    private static async Task Until(Func<bool> predicate)
    { var clock = Stopwatch.StartNew(); while (!predicate() && clock.Elapsed.TotalSeconds < PresentationWait.Limit.TotalSeconds) await Task.Delay(20); Check(predicate(), "Guide page state did not settle"); }
    private static void Check(bool condition, string message) { if (!condition) throw new InvalidOperationException(message); }
    private sealed class Startup : IStartupRegistration
    {
        internal bool Enabled, Blocked; internal int Calls;
        public StartupRegistrationState Read() => new(Enabled, true, Blocked ? StartupBlockReason.Disabled : StartupBlockReason.None);
        public bool Set(bool value) { Calls++; Enabled = value; return true; }
    }
}
