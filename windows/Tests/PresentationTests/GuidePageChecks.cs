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
        var session = new PreferencesSession(new(), async value => { configured++; await engine.SendAsync("configure", value); }, _ => { saved++; if (!reject) return true; reject = false; return false; });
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
            Check(window.ClientContent.ActualWidth == 720 && window.ClientContent.ActualHeight <= 560, "Welcome uses its 720-point layout and fits shorter work areas");
            var highlights = Find<ScrollViewer>(window, "guide.highlights");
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
            Check(Find<Button>(window, "welcome.next").IsDefault && !Has(window, "welcome.back"), "The first page offers only Continue");
            Capture(window.ClientContent, Path.Combine(output, "pages-welcome-1-" + language + (dark ? "-dark" : "-light") + ".png"));
            if (language == "en" && !dark)
            {
                guideAppearance.Set(guideAppearance.Current with { Animations = true });
                await Until(() => Find<Border>(body, "welcome.customize.highlight.1").Opacity == 1);
                await Until(() => AutomationProperties.GetName(map).Contains(ui.Text("welcome.quota.fast")));
                var paceRings = SelfAndDescendants(map).OfType<CompactQuotaGlyph>().ToArray();
                await Until(() => paceRings[1].Opacity == 0 && paceRings[2].Opacity == 1);
                window.Hide(); await Pump(); Check(!body.CarouselRunning, "Hiding the overview stops its timer");
                window.Show(); await Pump(); Check(body.CarouselRunning, "Showing the overview resumes its timer");
            }
            Space(Find<Button>(window, "welcome.next")); await Pump();
            Check(AutomationProperties.GetName(Find<StackPanel>(window, "welcome.progress")) == window.StepName(1) && highlightsPeer.GetName() == ui.Text("welcome.task.title"),
                "Space on Continue announces Reading a Task on the same content peer");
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
            // Both cards stay disabled until the save finishes, which can outlast the preference change on a slow runner.
            var notch = Find<RadioButton>(window, "welcome.mode.notch"); var free = Find<RadioButton>(window, "welcome.mode.free");
            Select(notch); await Until(() => session.Current.DisplayMode == "notch" && notch.IsEnabled && free.IsEnabled);
            Check(notch.IsChecked == true && free.IsChecked == false, "Choosing the island mode saves at once");
            var hide = Find<RadioButton>(window, "welcome.placement.hide.idle");
            var click = Find<RadioButton>(window, "welcome.placement.expand.click");
            var popups = Find<CheckBox>(window, "welcome.placement.popups");
            Select(hide); await Until(() => session.Current.IslandHideMode == "idle" && hide.IsEnabled);
            Select(click); await Until(() => session.Current.IslandExpandMode == "click" && click.IsEnabled);
            bool wasOn = session.Current.IslandAlertPopups;
            Toggle(popups); await Until(() => session.Current.IslandAlertPopups != wasOn && popups.IsEnabled);
            Select(free); await Until(() => session.Current.DisplayMode == "floating" && notch.IsEnabled && free.IsEnabled);
            Check(!hide.IsEnabled && click.IsEnabled, "A freely floating bar can change how it opens and keeps the hide choices disabled");
            Capture(window.ClientContent, Path.Combine(output, "pages-welcome-3-" + language + (dark ? "-dark" : "-light") + ".png"));
            // A service not found on this computer folds below the others. Its disclosure style comes from the
            // guide window's resources; looking it up in the application's crashed every such onboarding.
            snapshot = engine.LatestSnapshot! with { Modules = new[] { new EngineModule("codex", "automatic", true, true, Prominent: true),
                new EngineModule("claude", "automatic", true, true, Prominent: true), new EngineModule("deepseek", "automatic", true, true, Prominent: true),
                new EngineModule("workbuddy-ai", "enabled", false, true, DisplayName: "WorkBuddy AI", Prominent: true) } };
            Invoke(Find<Button>(window, "welcome.next")); await Pump();
            Check(AutomationProperties.GetName(Find<StackPanel>(window, "welcome.progress")) == window.StepName(3), "Continue reaches the services page");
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
            Check(settingsActions.Last() == "collapseExpand", "The click-to-open highlight opens Collapse & Expand");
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
        string? copied = null;
        using var appearance = new AppearanceFixture();
        var settings = new SettingsWindow(ui, session, startup, true, dark, engine, notifications: notifications, guideLinkLauncher: uri => { links.Add(uri); return true; }, guideCopyLink: value => copied = value, appearanceSource: appearance) { ShowActivated = false, IsHitTestVisible = false };
        settings.WelcomeRequested += () => welcomeActions++;
        try
        {
            settings.Show(); await Pump();
            // Help & Updates is a remembered page; its tabs, links and Support write nothing more.
            Select(Find<RadioButton>(settings, "settings.pane.about")); await Until(() => session.Current.LastSettingsPane == "about" && Has(settings, "settings.about.help"));
            await session.WaitForChangesAsync(); int beforeReadOnly = saved; string beforeBytes = JsonSerializer.Serialize(session.Current);
            // The app registers each module's colors from the engine, as here, before Help draws them.
            PacerPalette.RegisterModules(engine.LatestSnapshot?.Modules);
            Select(Find<RadioButton>(settings, "settings.about.help")); await Until(() => Has(settings, "help.module.codex"));
            // Help opens on the collapsed bar's marks, one topic at a time, as on the Mac.
            // Rows that link to Settings are templated with their button, a layout pass later.
            await Until(() => Has(settings, "help.move"));
            Check(Find<RadioButton>(settings, "help.topic.collapsed").IsChecked == true && Has(settings, "help.move") && Has(settings, "help.services") && !Has(settings, "help.hover"),
                "Help opens on the collapsed topic and explains dragging, snapping and reset");
            // Module colors fold behind one palette row and open to each service's color, as on the Mac.
            settings.UpdateLayout();
            var colors = Find<FrameworkElement>(settings, "help.services.codex");
            Check(!colors.IsVisible, "Module colors start folded behind a single palette");
            Invoke(Find<Button>(settings, "help.services.toggle")); await Pump(); settings.UpdateLayout();
            Check(colors.IsVisible && Has(settings, "help.services.claude") && Has(settings, "help.services.deepseek"), "Opening module colors lists each service with its color");
            settings.CapturePreview(Path.Combine(output, "pages-help-colors-" + language + (dark ? "-dark" : "-light") + ".png"));
            // On light glass the samples draw on the island's light face in its dark ink.
            PacerPalette.ApplyTone(true);
            try
            {
                Select(Find<RadioButton>(settings, "help.topic.expanded")); await Pump(); Find<FrameworkElement>(settings, "help.pace").BringIntoView(); await Pump();
                settings.CapturePreview(Path.Combine(output, "pages-help-expanded-glass-" + language + (dark ? "-dark" : "-light") + ".png"));
                Select(Find<RadioButton>(settings, "help.topic.collapsed")); await Pump(); Find<FrameworkElement>(settings, "help.move").BringIntoView(); await Pump();
                settings.CapturePreview(Path.Combine(output, "pages-help-collapsed-glass-" + language + (dark ? "-dark" : "-light") + ".png"));
            }
            finally { PacerPalette.ApplyTone(false); }
            Select(Find<RadioButton>(settings, "help.topic.expanded")); await Pump(); Select(Find<RadioButton>(settings, "help.topic.collapsed")); await Pump();
            colors = Find<FrameworkElement>(settings, "help.services.codex");
            Invoke(Find<Button>(settings, "help.services.toggle")); await Pump(); settings.UpdateLayout();
            Invoke(Find<Button>(settings, "help.services.toggle")); await Pump(); settings.UpdateLayout();
            Check(!colors.IsVisible, "Module colors fold again");
            var enable = SelfAndDescendants(settings).OfType<TextBlock>().Single(text => text.Text == ui.Text("help.enable.detail"));
            Check(enable.Visibility != Visibility.Visible, "The module footer stays hidden on the bar topics");
            Check(new[] { "help.welcome", "guide.link.manual", "guide.link.issues" }.All(id => Find<Button>(settings, id).Focusable && AutomationProperties.GetHelpText(Find<Button>(settings, id)).Length > 0),
                "Help's three ways in are keyboard buttons that say where they lead");
            // Help may already be open from the remembered tab, so let its chips lay out first.
            await Pump(); settings.UpdateLayout();
            CheckHelpProviderText(settings, ((SolidColorBrush)settings.Resources["SettingsPrimary"]).Color);
            Select(Find<RadioButton>(settings, "help.topic.expanded")); await Pump();
            Check(Has(settings, "help.hover") && !Has(settings, "help.move"), "The expanded topic replaces the collapsed marks");
            await CheckContextHelp(settings, ui, appearance, Path.Combine(output, "pages-help-expanded-" + language + (dark ? "-dark" : "-light") + ".png"));
            foreach (string provider in new[] { "claude", "deepseek", "codex" })
            {
                Select(Find<RadioButton>(settings, "help.module." + provider)); await Pump();
                Check(Has(settings, "help." + provider + (provider == "deepseek" ? ".balance" : ".quota")) && !Has(settings, "help.hover") && enable.Visibility == Visibility.Visible,
                    "Module topics show only their own samples and how to turn modules on or off");
            }
            await CheckCollaborationHelp(settings, ui, enable, Path.Combine(output, "pages-help-collaboration-" + language + (dark ? "-dark" : "-light")));
            Select(Find<RadioButton>(settings, "help.topic.collapsed")); await Pump();
            appearance.Set(appearance.Current with { HighContrast = true }); await Pump(); settings.UpdateLayout();
            CheckHelpProviderText(settings, appearance.Current.Colors.Text);
            appearance.Set(appearance.Current with { HighContrast = false }); await Pump(); settings.UpdateLayout();
            CheckHelpProviderText(settings, ((SolidColorBrush)settings.Resources["SettingsPrimary"]).Color);
            Invoke(Find<Button>(settings, "help.welcome")); await Pump(); Check(welcomeActions == 1, "Help can reopen the welcome guide");
            foreach (string action in new[] { "manual", "issues" }) { Invoke(Find<Button>(settings, "guide.link." + action)); await Pump(); }
            settings.CapturePreview(Path.Combine(output, "pages-help-" + language + (dark ? "-dark" : "-light") + ".png"));
            Find<Button>(settings, "guide.link.issues").BringIntoView(); await Pump();
            settings.CapturePreview(Path.Combine(output, "pages-help-end-" + language + (dark ? "-dark" : "-light") + ".png"));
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
                folds[0].IsExpanded = false; await Pump();
            }
            Invoke(Find<Button>(settings, "guide.releaseNotes")); await Pump();
            Check(session.Current.WhatsNewVersion == null, "Settings lists all release history without marking it seen");
            Check(links.Count == 8 && links.All(uri => uri.Scheme == "https"), "All eight requested public links dispatch once without page network access");
            foreach (var (topic, key, destination) in new[] { ("collapsed", "help.customize.layout", "collapsedBar"),
                ("collapsed", "help.move.position", "position"), ("expanded", "help.hover.collapse_expand", "collapseExpand") })
            {
                await settings.NavigateAsync("help");
                await Until(() => Has(settings, "help.topic." + topic)); Select(Find<RadioButton>(settings, "help.topic." + topic)); await Pump();
                string row = key[..key.LastIndexOf('.')];
                Check(SelfAndDescendants(Find<Grid>(settings, row)).OfType<TextBlock>().Any(label => label.Text == ui.Text(key)),
                    "The help row names its current Settings destination");
                Invoke(Find<Button>(settings, row + ".link"));
                await Until(() => session.Current.LastSettingsPane == SettingsWindow.CanonicalPane(destination)
                    && (destination != "collapsedBar" || session.Current.SettingsLayoutTab == destination));
            }
            UIElement escapeTarget = settings;
            if (PresentationInput.Background)
            {
                // Settings can still cancel a close after LastSettingsPane changes. Its editors
                // become available again when navigation finishes.
                var popups = Find<CheckBox>(settings, "settings.collapseExpand.popups");
                await PresentationWait.UntilAsync(() => popups.IsVisible && popups.IsEnabled, "Collapse & Expand must accept input before Escape");
                FocusManager.SetFocusedElement(settings, popups);
                Check(FocusManager.GetFocusedElement(settings) == popups, "The pop-ups switch must have logical focus before Escape");
                escapeTarget = popups;
            }
            Escape(escapeTarget); Check(!settings.IsVisible, "Escape closes the auxiliary settings pages");
        }
        finally { settings.AllowClose = true; settings.Close(); }
        Console.WriteLine("PASS guide pages " + language + (dark ? "-dark" : "-light") + ": welcome, history, read-only help/support, links, keyboard and UIA");
    }
    private static async Task CheckContextHelp(SettingsWindow settings, UiText ui, AppearanceFixture appearance, string capture)
    {
        var pace = Find<Grid>(settings, "help.pace"); var row = Find<Grid>(settings, "help.context");
        Check(((Panel)pace.Parent).Children.OfType<Grid>().TakeLast(2).SequenceEqual([pace, row]), "Context usage follows pace at the end of Expanded Panel help");
        row.BringIntoView(); await Pump(); settings.UpdateLayout();
        var labels = SelfAndDescendants(row).OfType<TextBlock>().ToArray();
        Check(labels.Select(label => label.Text).SequenceEqual([ui.Text("help.context.title"), ui.Text("help.context.detail")]), "The context row shows its localized title and detail");
        var rowBounds = new Rect(row.RenderSize); rowBounds.Inflate(1, 1);
        foreach (var label in labels)
        {
            var bounds = new Rect(label.RenderSize); bounds.Inflate(1, 1);
            var end = label.ContentEnd.GetCharacterRect(LogicalDirection.Backward);
            Check(label.IsVisible && label.TextWrapping == TextWrapping.Wrap && label.TextTrimming == TextTrimming.None && end.Height > 0 && bounds.Contains(end)
                && rowBounds.Contains(label.TransformToAncestor(row).TransformBounds(new Rect(label.RenderSize))),
                "The full context label fits its row: " + label.Text);
        }
        var icons = SelfAndDescendants(row).OfType<TaskStatusIcon>().ToArray();
        Check(icons.Select(icon => icon.Face).SequenceEqual(["working:sparkle", "solid:checkmark.circle", "compacting"])
            && icons.All(icon => icon.IsVisible && icon.ShowsLevel && !icon.Ring.IsVisible
                && icon.LayoutTransform.TransformBounds(new Rect(icon.RenderSize)).Size == new Size(20, 20)),
            "The context samples show levels on the working orb, unread disc and compacting orb at task line size");
        Check(icons[2].Pressing, "The compacting sample presses while animations are on");
        appearance.Set(appearance.Current with { Animations = false }); await Pump();
        Check(!icons[2].Pressing && icons.Select(icon => icon.LevelHeightShown).SequenceEqual(new[] { 0.35, 0.7, 0.85 }.Select(TaskStatusIcon.LevelHeight)),
            "With animations off, the samples hold their context levels and the compacting symbol stays still");
        settings.CapturePreview(capture);
        appearance.Set(appearance.Current with { Animations = true }); await Pump();
    }
    /// Help → Collaboration: the guide's card from Settings, as a plain list beside the same demo,
    /// with a way to the settings; nothing ticks, and nothing closes it.
    private static async Task CheckCollaborationHelp(SettingsWindow settings, UiText ui, TextBlock footer, string capture)
    {
        Select(Find<RadioButton>(settings, "help.topic.collaboration")); await Pump(); settings.UpdateLayout();
        var card = SelfAndDescendants(settings).OfType<CollaborationIntro>().Single();
        Check(AutomationProperties.GetAutomationId(card) == "help.collaboration" && footer.Visibility != Visibility.Visible && !Has(settings, "help.hover") && !Has(settings, "help.move")
            && card.Finish == null && card.Ticks.All(tick => !tick) && card.TurnOnButton == null && !Has(settings, "settings.collaboration.intro.close"),
            "Collaboration opens on the guide's card, alone, with nothing to tick or close");
        Check(Equals(Find<Button>(settings, "help.collaboration.open_settings").Content, ui.Text("collab.intro.open_settings")) && card.PhraseButtons.Count() == 2
            && SelfAndDescendants(card).OfType<TextBlock>().Any(text => text.Inlines.OfType<System.Windows.Documents.Run>().Any(run => run.Text == "/pacer:codex")),
            "Its steps lead to the settings, give two phrases to copy and name the command");
        Check(card.Demo.Caption.Length > 0 && Enumerable.Range(1, 5).All(step => Has(settings, "collaboration.intro.demo.step." + step)), "The same demo plays beside the steps");
        card.BringIntoView(); await Pump(); settings.UpdateLayout();
        settings.CapturePreview(capture + ".png");
    }
    private static void CheckHelpProviderText(SettingsWindow window, Color expected)
    {
        // The chips may have been built in this same pass; read them laid out.
        window.UpdateLayout();
        var background = ((SolidColorBrush)window.Resources["SettingsBackground"]).Color;
        foreach (string provider in new[] { "codex", "claude", "deepseek" })
        {
            var tab = Find<RadioButton>(window, "help.module." + provider); tab.ApplyTemplate();
            var label = SelfAndDescendants(tab).OfType<TextBlock>().SingleOrDefault();
            Check(label != null && label.Text == AutomationProperties.GetName(tab), "Help provider names render as the segmented choice's own text");
            // The caller switches high contrast on and off; matching colors after each switch prove the label follows the theme live.
            Check(label!.Foreground is SolidColorBrush brush && brush.Color == expected && brush.Color.A == 255
                && Contrast(brush.Color, background) >= 4.5, "Help provider names remain readable in light, dark and system high-contrast colors");
        }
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
