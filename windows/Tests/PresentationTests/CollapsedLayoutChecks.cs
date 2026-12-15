using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Nodes;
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

internal static class CollapsedLayoutChecks
{
    internal static async Task CheckRateGeometry(EngineClient projections)
    {
        await Until(() => projections.LatestSnapshot?.CompactContext != null);
        var snapshot = projections.LatestSnapshot!;
        var values = JsonNode.Parse(snapshot.CompactContext!.Value.GetRawText())!.AsObject();
        values["attention"] = false;
        await using var commands = new EngineClient();
        var island = new IslandWindow(commands, true, false, animationOverride: true,
            screenGeometry: PresentationTestDisplay.Current == null ? () => (new(0, 0, 1440, 900), new(0, 0, 1440, 860)) : PresentationWait.ReferenceScreen) { IsHitTestVisible = false, ShowActivated = false };
        var preferences = new DesktopPreferences { IslandAppearance = "classic", CompactBarSize = "large", ShowInFullscreen = true,
            CompactLayout = """{"version":9,"leading":["activity","status","tps","firstOutput"],"trailing":["quotaGauge","quota","timeRemaining"]}""" };
        int frames = 0;
        island.FrameApplied += _ => frames++;
        try
        {
            island.Show();
            foreach (var (display, position, strip) in new[] { ("floating", "center", false), ("notch", "center", false), ("floating", "topLeft", true) })
            {
                island.ApplyPreferences(preferences with { DisplayMode = display, Position = position, PositionChosen = true });
                await ShowRate(null, "000", "0");
                var initial = island.LogicalTarget;
                frames = 0;
                foreach (var (rate, text) in new[] { (7, "007"), (83, "083"), (102, "102"), (999, "999") })
                {
                    await ShowRate(rate, text, rate.ToString(System.Globalization.CultureInfo.InvariantCulture));
                    Check(island.LogicalTarget == initial, $"{display}/{position}: the three digits must keep the same bounds");
                }
                await ShowRate(null, "000", "0");
                Check(island.LogicalTarget == initial && frames == 0, $"{display}/{position}: idle and three-digit updates must not animate the window size");
                if (display == "floating" && !strip)
                {
                    await ShowRate(1200, "1200", "1200");
                    var wider = island.LogicalTarget;
                    Check(wider.Width > initial.Width && Math.Abs(wider.X + wider.Width / 2 - initial.X - initial.Width / 2) <= 1,
                        "A four-digit floating rate widens the bar about the same center");
                    await ShowRate(83, "083", "83");
                    Check(island.LogicalTarget == initial, "The floating bar returns to the original bounds");
                }
                // On the strip the magnitude moves under the number, beside t/s: 1 over "k t/s".
                else if (strip) await ShowRate(999.5, "1", "1000", "k t/s");
                else await ShowRate(999.5, "1.0k", "1000");

                async Task ShowRate(double? rate, string text, string spoken, string? unit = null)
                {
                    if (rate is double number) values["rate"] = number;
                    else values.Remove("rate");
                    values["rateFresh"] = rate.HasValue;
                    island.ReceiveSnapshot(snapshot with { CompactContext = JsonSerializer.SerializeToElement(values), RateIsFresh = rate.HasValue });
                    string id = strip ? "compact.strip.tps" : "compact.row.tps";
                    Button? button = null;
                    await Until(() => (button = SelfAndDescendants(island).OfType<Button>()
                        .FirstOrDefault(value => value.IsVisible && AutomationProperties.GetAutomationId(value) == id))?.Content is CompactValueView view
                        && view.Text == text && (unit == null || view.UnitText == unit),
                        $"{display}/{position} {id} showing {text} {unit}");
                    await island.WaitForPresentationAsync();
                    Check(AutomationProperties.GetName(button!) == spoken + " t/s", "UI Automation reports the rate without padding or abbreviation");
                }
            }
            Console.WriteLine("PASS floating, attached and docked TPS geometry and accessibility");
        }
        finally { island.AllowClose = true; island.Close(); }
    }

    internal static async Task Run(string language, bool dark, bool animations, string output)
    {
        var engine = new EngineClient();
        var preferences = new DesktopPreferences { IslandAppearance = "classic", LastSettingsPane = "layout", SettingsLayoutTab = "collapsedBar", ShowInFullscreen = true };
        int configurations = 0, saves = 0; bool reject = false;
        var session = new PreferencesSession(preferences, async value => { configurations++; await engine.SendAsync("configure", value); }, _ => { saves++; if (reject) { reject = false; return false; } return true; });
        var island = new IslandWindow(engine, true, language == "zh-Hans", animationOverride: animations,
            screenGeometry: PresentationWait.ReferenceScreen) { IsHitTestVisible = false, ShowActivated = false };
        session.Changed += island.ApplyPreferences;
        var window = new SettingsWindow(UiText.For(language == "zh-Hans"), session, new Startup(), true, dark, engine) { IsHitTestVisible = false, ShowActivated = false };
        string name = language + (dark ? "-dark" : "-light") + (animations ? "-motion" : "-reduced");
        try
        {
            island.ApplyPreferences(preferences); island.Show(); window.Show();
            await engine.StartAsync(Path.Combine(AppContext.BaseDirectory, "Engine/PacerEngine.exe"), true, language, referenceFixture: true, demoCodexWindows: true);
            await Pump(); await island.WaitForPresentationAsync();
            var editor = SelfAndDescendants(window).OfType<CompactLayoutEditorView>().Single();
            Check(Math.Abs(window.ClientContent.ActualWidth - SettingsWindow.DefaultWidth) < 0.5 && Math.Abs(window.ClientContent.ActualHeight - SettingsWindow.DefaultHeight) < 0.5 && editor.ActualWidth <= SettingsWindow.ColumnWidth,
                "The inline editor must fit the main window's page column");
            Check(engine.LatestSnapshot!.CompactContext != null, "The engine must provide a sanitized compact context");
            string[] everyProvider = ["codex", "claude", "deepseek"];
            var context = engine.LatestSnapshot!.CompactContext!.Value;
            await Until(() => NativeCompactBar.Shared.Read(session.Current, language, everyProvider, context).Components.Length > 0);
            var faster = System.Text.Json.Nodes.JsonNode.Parse(context.GetRawText())!.AsObject();
            faster["rate"] = (faster["rate"] is { } rate ? rate.GetValue<double>() : 0) + 17.5;
            var pending = NativeCompactBar.Shared.Read(session.Current, language, everyProvider, System.Text.Json.JsonSerializer.SerializeToElement(faster));
            Check(pending.Components.Length == 0 && NativeCompactBar.Shared.LastPending, "A new rate reports a pending projection, so the island can keep its displayed bar");
            var leading = (StackPanel)island.FindName("HeaderLeading"); var watch = Stopwatch.StartNew();
            while (watch.Elapsed < TimeSpan.FromSeconds(1.5))
            {
                Check(leading.Children.Count > 0 && leading.Children.Cast<FrameworkElement>().All(value => value.Name != "enginePlaceholder"),
                    "Live source updates never blank the collapsed bar between projections");
                await Task.Delay(20);
            }
            window.CapturePreview(Path.Combine(output, "settings-collapsed-" + name + "-initial.png"));
            var tps = Find<FrameworkElement>(window, "compact.chip.tps");
            await Until(() => editor.IsEnabled);
            await session.WaitForChangesAsync();
            Check(session.Current.CompactBarConfiguration == null, "Reading the standard island with a context leaves it unsaved");
            int beforeClick = saves;
            Point start = Centre(tps, editor); string? unchanged = session.Current.CompactBarConfiguration;
            Check(editor.BeginPointer("tps", start), "A visible chip must accept its pointer");
            editor.MovePointer(start + new Vector(2, 0), true); await editor.EndPointer(start + new Vector(2, 0));
            Check(session.Current.CompactBarConfiguration == unchanged && saves == beforeClick, "A movement below the original five-point drag threshold cannot edit");
            var lane = Find<FrameworkElement>(window, "compact.lane.trailing"); var box = new Rect(lane.TranslatePoint(new Point(), editor), lane.RenderSize);
            Point end = new(box.Right - 2, box.Bottom - 2);
            ulong before = engine.LatestSnapshot!.Sequence;
            Check(editor.BeginPointer("tps", start), "The source chip must remain usable"); editor.MovePointer(end, true); await editor.EndPointer(end); await Pump();
            var state = await NativeCompactBar.Shared.ReadAsync(session.Current, language, ["codex", "claude", "deepseek"]);
            Check(session.Current.CompactBarConfiguration != null && state.EditorTrailing.Last() == "tps" && !state.EditorLeading.Contains("tps"),
                "The first drag saves the layout with the shared component at the lane end");
            Check(configurations == 0 && engine.LatestSnapshot.Sequence == before, "Layout edits cannot configure the engine or request another snapshot");
            await Until(() => ((StackPanel)island.FindName("HeaderTrailing")).Children.Cast<Button>().Any(value => AutomationProperties.GetAutomationId(value) == "compact.row.tps"));
            await island.WaitForPresentationAsync();
            Check(((StackPanel)island.FindName("HeaderTrailing")).Children.Cast<Button>().Any(value => AutomationProperties.GetAutomationId(value) == "compact.row.tps"),
                "The real header must reflect the changed lane");
            await Until(() => editor.IsEnabled);
            var moved = Find<FrameworkElement>(window, "compact.chip.tps");
            int beforeKeyboard = saves;
            Check(PressKey(window, moved, Key.Left), "The enabled current chip must handle keyboard reordering");
            await session.WaitForChangesAsync();
            state = await NativeCompactBar.Shared.ReadAsync(session.Current, language, ["codex", "claude", "deepseek"]);
            Check(saves == beforeKeyboard + 1 && state.EditorTrailing.LastOrDefault() is { } last && last != "tps",
                "Keyboard ordering must save once and move the shared component left");
            Check(configurations == 0, "Keyboard ordering is a presentation-only edit");
            state = await NativeCompactBar.Shared.ReadAsync(session.Current, language, ["codex", "claude", "deepseek"]);
            string[] missing = state.Components.Where(value => value.Available && !value.Shown).Select(value => value.Id).ToArray();
            // A tile only selects: its settings open with a note, and the bar stays as it was.
            string? arranged = session.Current.CompactBarConfiguration;
            Invoke(Find<Button>(window, "compact.component." + missing[0])); await Pump();
            Check(session.Current.CompactBarConfiguration == arranged && Find<TextBlock>(window, "compact.inspector.title").Text == state.Components.Single(value => value.Id == missing[0]).Label
                && Find<TextBlock>(window, "compact.inspector.notice").IsVisible, "Clicking a tile selects its component without adding it to the bar");
            foreach (string id in missing)
            {
                await Until(() => editor.IsEnabled);
                var add = Find<Button>(window, "compact.component." + id + ".toggle"); Invoke(add);
                await Until(() => Equals(add.Tag, "added") && add.IsEnabled);
            }
            Check(Find<TextBlock>(window, "compact.inspector.title").Text == state.Components.Single(value => value.Id == missing[0]).Label
                && !Find<TextBlock>(window, "compact.inspector.notice").IsVisible, "The round buttons add components and keep the selection");
            // Each component's settings live in the inspector once it is selected, as on the Mac.
            window.SelectCompactComponent("activity"); await Pump();
            Check(Find<TextBlock>(window, "compact.inspector.title").Text == state.Components.Single(value => value.Id == "activity").Label && Find<ComboBox>(window, "compact.singleTask").IsVisible, "The activity card shows its single-task setting");
            Select(Find<ComboBox>(window, "compact.singleTask"), "count");
            await Until(() => CompactBarSettings.Read(session.Current.CompactBarConfiguration)?.SingleTask == "count" && editor.IsEnabled);
            int creditEdits = await CheckQuotaSettings(window, island, session, language, everyProvider, context, Path.Combine(output, "settings-quota-card-" + name));
            Check(configurations == creditEdits, "Readout and ring choices cannot restart sources");
            configurations = 0;
            island.Reveal(); await island.WaitForPresentationAsync();
            var header = ((StackPanel)island.FindName("HeaderLeading")).Children.Cast<Button>()
                .Concat(((StackPanel)island.FindName("HeaderTrailing")).Children.Cast<Button>()).ToArray();
            var surface = (Grid)island.FindName("HeaderContent");
            foreach (var button in header)
            {
                var bounds = new Rect(button.TranslatePoint(new Point(), surface), button.RenderSize);
                Check(bounds.Left >= -1 && bounds.Right <= surface.ActualWidth + 1, "The actual compact values must fit their measured header");
            }
            island.CapturePreview(Path.Combine(output, "collapsed-all-components-" + name + ".png"));
            // The open panel leaves the bar's own components at full strength.
            Check(header.All(value => Math.Abs(value.Opacity - 1) < .001), "Expanding keeps every bar component at full strength");
            PressKey(island, island, Key.Escape); await island.WaitForPresentationAsync();
            Check(header.All(value => Math.Abs(value.Opacity - 1) < .001), "Collapsing keeps every bar component at full strength");
            var status = Find<Button>(window, "compact.component.status.toggle"); bool original = Equals(status.Tag, "added");
            reject = true; Invoke(status); await Until(() => !reject && status.IsEnabled);
            await island.WaitForPresentationAsync();
            Check(Equals(status.Tag, "added") == original && SelfAndDescendants(island).OfType<Button>().Any(value => AutomationProperties.GetAutomationId(value) == "compact.row.status") == original,
                "A failed write must restore the editor's acknowledged state");
            Check(configurations == 0, "A failed presentation write cannot reconfigure a source");
            var scroller = Find<ScrollViewer>(window, "settings.content"); scroller.ScrollToTop(); await Pump();
            foreach (var chip in SelfAndDescendants(editor).OfType<FrameworkElement>().Where(value => AutomationProperties.GetAutomationId(value).StartsWith("compact.chip.", StringComparison.Ordinal)))
            {
                Rect bounds = new(chip.TranslatePoint(new Point(), editor), chip.RenderSize);
                Check(bounds.Left >= -1 && bounds.Right <= editor.ActualWidth + 1, "Wrapped chips cannot clip outside either lane");
                Check(UIElementAutomationPeer.CreatePeerForElement(chip)?.GetName().Length > 0, "Every reorder handle must expose a readable accessibility name");
            }
            window.CapturePreview(Path.Combine(output, "settings-collapsed-" + name + "-top.png"));
            scroller.ScrollToBottom(); await Pump(); window.CapturePreview(Path.Combine(output, "settings-collapsed-" + name + "-bottom.png"));
            var hidden = Find<FrameworkElement>(window, "compact.chip.firstOutput");
            string? old = session.Current.CompactBarConfiguration; int oldSaves = saves;
            await window.NavigateAsync("appearance");
            PressKey(window, hidden, Key.Right); await Pump();
            Check(session.Current.CompactBarConfiguration == old && saves == oldSaves + 1, "Cached handles from a removed pane cannot reorder");
            await window.NavigateAsync("layout", "collapsedBar"); await Pump();
            string? beforeRestore = session.Current.CompactBarConfiguration;
            Invoke(Find<Button>(window, "compact.restore"));
            await Until(() => session.Current.CompactBarConfiguration != beforeRestore && Find<Button>(window, "compact.restore").IsEnabled);
            var restored = CompactBarSettings.Read(session.Current.CompactBarConfiguration)!;
            Check(restored.SingleTask == "stage" && restored.Quotas.Count == 1 && restored.Shared == new CompactSharedSettings(true, true),
                "Restore uses Core's standard layout and shared choices for the enabled services");
            var warning = Find<Button>(window, "compact.component.warnings.toggle"); Invoke(warning);
            await Until(() => Equals(warning.Tag, "add") && warning.IsEnabled);
            await window.NavigateAsync("reminders"); await Pump();
            var fiveHour = Find<CheckBox>(window, "settings.reminders.fiveHour");
            await Until(() => fiveHour.IsEnabled);
            Check(!fiveHour.IsChecked.GetValueOrDefault(), "Removing the warnings slot must make its reminder switches read off");
            // The reminders that follow the bar's warnings notify only while it shows them. The engine
            // learns only that, read from the layout as Core reads it, including earlier schemas.
            foreach (string? saved in new[] { session.Current.CompactLayout, null, "{", "{\"version\":99}",
                "{\"version\":6,\"leading\":[\"statusIcon\"],\"trailing\":[\"quotaWarning\",\"quota\"]}",
                "{\"version\":1,\"leading\":[\"activity\"],\"center\":[\"freshness\"],\"trailing\":[\"quota\"]}",
                "{\"version\":11,\"leading\":[\"activity\"],\"trailing\":[\"quota\"],\"warnings\":[\"fiveHour\"]}" })
            {
                var read = await NativeCompactBar.Shared.ReadAsync(session.Current with { CompactLayout = saved, CompactBarConfiguration = null }, language, ["codex", "claude", "deepseek"]);
                Check(DesktopPreferences.WarningsOnBar(saved) == read.Components.Single(value => value.Id == "warnings").Shown,
                    "The engine's warnings flag must match the bar's own reading of " + (saved ?? "no saved layout"));
            }
            Check(!DesktopPreferences.WarningsOnBar(session.Current.CompactBarConfiguration), "Without the warnings slot the engine is told the bar shows none");
            Toggle(fiveHour);
            await Until(() => session.Current.WarningKinds.SequenceEqual(new[] { "fiveHour" }));
            Check(DesktopPreferences.WarningsOnBar(session.Current.CompactBarConfiguration), "Choosing a reminder restores the slot, and with it the notifications");
            Check((await NativeCompactBar.Shared.ReadAsync(session.Current, language, ["codex", "claude", "deepseek"])).EditorTrailing.First() == "warnings",
                "Choosing one reminder must restore the slot at the start with only that kind");
            await window.NavigateAsync("layout", "collapsedBar"); await Pump();
            // The warnings card keeps their style and limit and links to Notifications for the kinds.
            window.SelectCompactComponent("warnings"); await Pump();
            var chooseKinds = Find<Button>(window, "compact.warnings.choose");
            await Until(() => chooseKinds.IsVisible);
            Invoke(chooseKinds);
            await Until(() => Find<RadioButton>(window, "settings.pane.notifications").IsChecked == true);
            await window.NavigateAsync("layout", "collapsedBar"); await Pump();
            window.SelectCompactComponent("warnings"); await Pump();
            var dot = Find<RadioButton>(window, "compact.option.warningStyle.dot"); Select(dot);
            await Until(() => CompactBarSettings.Read(session.Current.CompactBarConfiguration)!.Choices.WarningStyle == "dot");
            Check(CompactBarSettings.Read(session.Current.CompactBarConfiguration)!.Choices.WarningLimit == 2, "Each choice is saved on its own, keeping the others");
            await session.ChangeAsync(p => p with { Position = "bottomLeft", DisplayMode = "floating" }); await island.WaitForPresentationAsync();
            Check(SelfAndDescendants(island).OfType<Button>().Where(value => AutomationProperties.GetAutomationId(value).StartsWith("compact.strip.", StringComparison.Ordinal)).All(value =>
                !AutomationProperties.GetAutomationId(value).EndsWith(".status", StringComparison.Ordinal)),
                "The side strip must retain its saved components while omitting the two word labels");
            island.CapturePreview(Path.Combine(output, "collapsed-strip-" + name + ".png"));
            // Each size scales the live bar and strip; materials repaint the same bar.
            island.CollapseForAutomation();
            foreach (var (size, height, strip, material) in new[] { ("small", 32.0, 28.0, "liquidGlass"), ("large", 42.0, 37.0, "graphite"), ("extraLarge", 48.0, 43.0, "liquidGlassLight"), ("standard", 36.0, 32.0, "classic") })
            {
                await session.ChangeAsync(p => p with { CompactBarSize = size, IslandAppearance = material, Position = "center", DisplayMode = "floating", IslandPlacement = null });
                await island.WaitForPresentationAsync();
                Check(island.LogicalTarget.Height == height && island.VisibleHeight == height, $"The {size} bar is {height} points high");
                Check(PacerPalette.Light == (material == "liquidGlassLight"), "Only Light Liquid Glass turns the island's inks light");
                if (PacerPalette.Light)
                {
                    // Every word on the light bar and in the light panel takes a dark ink.
                    PaleText(island, "The light bar");
                    Check(SelfAndDescendants(island).OfType<ActivityBadge>().Where(badge => badge.IsVisible).All(badge =>
                        badge.OrbitCodexShade == ((SolidColorBrush)PacerPalette.Codex).Color), "The badge's orbit redraws in the light shades");
                    island.Reveal(); await island.WaitForPresentationAsync(); await Pump();
                    PaleText(island, "The light panel");
                    island.CapturePreview(Path.Combine(output, "expanded-" + material + "-" + name + ".png"));
                    island.CollapseForAutomation(); await island.WaitForPresentationAsync();
                }
                Check(island.RimSides == "tblr" && island.Decoration.Shadow && island.Decoration.Shoulders.Length == 0,
                    "A floating bar draws its rim on every side and casts a shadow, with no shoulders");
                island.CapturePreview(Path.Combine(output, "collapsed-" + size + "-" + material + "-" + name + ".png"));
                await session.ChangeAsync(p => p with { Position = "topLeft", PositionChosen = true });
                await island.WaitForPresentationAsync();
                // Glass cannot be painted outside its window, so only an opaque strip has shoulders.
                Check(island.VisibleWidth == strip && island.RimSides == "tbr" && island.Decoration.Shoulders == (island.GlassVisible ? "" : "l") && !island.Decoration.Shadow,
                    $"The {size} strip is {strip} points wide, with shoulders against the screen unless it is glass, and no rim there");
                await session.ChangeAsync(p => p with { Position = "center" });
            }
            await session.ChangeAsync(p => p with { DisplayMode = "notch" }); await island.WaitForPresentationAsync();
            Check(island.VisibleHeight == 36 && island.RimSides == "blr" && island.Decoration.Shoulders == "t",
                "An attached bar without a camera housing takes the size's height and flares into the screen top");
            island.CapturePreview(Path.Combine(output, "collapsed-attached-" + name + ".png"));
        }
        finally
        {
            await engine.DisposeAsync(); window.AllowClose = true; window.Close(); island.AllowClose = true; island.Close();
            // The inks are shared; a failed case must not leave the next one light.
            PacerPalette.ApplyTone(false);
        }
    }
    /// Returns the credit figure edits it made; the engine formats that figure, so only they configure it.
    private static async Task<int> CheckQuotaSettings(SettingsWindow window, IslandWindow island, PreferencesSession session,
        string language, string[] providers, JsonElement context, string capture)
    {
        var ui = UiText.For(language == "zh-Hans");
        var engine = NativeCompactBar.Shared;
        var legacy = new DesktopPreferences
        {
            CompactLayout = """{"version":11,"leading":["quotaGauge","quota"],"trailing":["timeRemaining"],"warnings":[]}""",
            CompactMetric = "pace", QuotaRingOuter = "codex", QuotaRingInner = "none", CodexQuotaWindow = "5h",
            CompactComponentOptions = """{"paceTick":false,"statusWidth":"long"}"""
        };
        var migrated = await engine.ReadAsync(legacy, language, providers, context);
        var migration = new PreferencesSession(legacy, _ => Task.CompletedTask, _ => true);
        engine.Read(legacy, language, providers, context, session: migration);
        await migration.WaitForChangesAsync();
        Check(migration.Current.CompactBarConfiguration == migrated.ConfigurationJSON && migration.Current.CompactLayout == legacy.CompactLayout,
            "A context saves the imported layout and keeps the released settings");
        var imported = migrated.Settings!.Quotas.Single();
        Check(migrated.EditorLeading.SequenceEqual([imported.Key]) && migrated.EditorTrailing.Length == 0 &&
            imported.Value is { Show: "ringAndNumber", Number: "pace", NumberFrom: "first" } &&
            migrated.Settings.Shared?.PaceTick == false && migrated.Choices.StatusWidth == "long",
            "The released adjacent gauge and number migrate together in their lane with the chosen metric and window");

        var editor = SelfAndDescendants(window).OfType<CompactLayoutEditorView>().Single();
        bool Ready() => editor.IsEnabled && Find<Button>(window, "compact.restore").IsEnabled;
        T? Visible<T>(string key) where T : FrameworkElement => SelfAndDescendants(window).OfType<T>()
            .FirstOrDefault(control => control.IsVisible && AutomationProperties.GetAutomationId(control) == "compact.quota." + key);
        CompactBarSettings Saved() => CompactBarSettings.Read(session.Current.CompactBarConfiguration)!;
        var initial = Saved();
        var add = Find<Button>(window, "compact.component.quotaComponent.toggle");
        Invoke(add);
        await Until(() => Saved().Quotas.Count == initial.Quotas.Count + 1 && Ready() && Visible<RadioButton>("track.one")?.IsChecked == true);
        string id = Saved().Quotas.Keys.Except(initial.Quotas.Keys).Single();
        string[] ids = Saved().Leading.Concat(Saved().Trailing).Where(Saved().Quotas.ContainsKey).ToArray();
        string Title(string key) => ui.Text("layout.quota_component.numbered").Replace("%ld", (Array.IndexOf(ids, key) + 1).ToString());
        var title = Find<TextBlock>(window, "compact.inspector.title");
        Check(title.Text == Title(id), "Add selects and numbers the new quota instance");
        var tile = Find<Button>(window, "compact.component.quotaComponent");
        // A button's automation Invoke posts its click, so wait for the selection to follow.
        Invoke(tile);
        await Until(() => title.Text == Title(ids[0]));
        var chip = Find<FrameworkElement>(window, "compact.chip." + id);
        ((IInvokeProvider)UIElementAutomationPeer.CreatePeerForElement(chip)!.GetPattern(PatternInterface.Invoke)!).Invoke();
        await Until(() => title.Text == Title(id));
        Check(Visible<RadioButton>("number.pace") == null && Visible<RadioButton>("paceTick.true") != null,
            "Selecting the ring-only preview opens its shared settings and hides its number choices");

        async Task Service(int index, string provider)
        {
            var menu = Visible<ComboBox>("service." + index)!;
            Select(menu, provider);
            await Until(() => Ready() && (index == 0 ? Saved().Quotas[id].First : Saved().Quotas[id].Second)?.Provider == provider
                && Equals(Visible<ComboBox>("service." + index)?.SelectedValue, provider));
        }
        async Task Pick(string field, string value, Func<bool> saved)
        {
            Select(Visible<RadioButton>(field + "." + value)!);
            await Until(() => Ready() && saved() && Visible<RadioButton>(field + "." + value)?.IsChecked == true);
        }
        string Q(string key) => ui.Text("layout.quota_component." + key);
        string Period(string period) => ui.Text(period == "5h" ? "settings.window_five_hour" : "settings.window_weekly");
        bool Shows(string text) => SelfAndDescendants(window).OfType<TextBlock>().Any(t => t.IsVisible && t.Text == text);
        string Name(string provider) => migrated.QuotaServices.Single(service => service.Provider == provider).Name;
        await Service(0, "codex");
        await Pick("show", "ringAndNumber", () => Saved().Quotas[id].Show == "ringAndNumber");
        Check(Visible<TextBlock>("hint")?.Text == Q("hint.split") && Shows(Name("codex") + " · " + Period("5h") + " + " + Period("7d")),
            "One Codex service sums up both periods and says the ring splits between them");
        async Task Capture(string key, string suffix)
        {
            Visible<FrameworkElement>(key)!.BringIntoView(); await Pump();
            window.CapturePreview(capture + "-" + suffix + ".png");
        }
        // As on the Mac, each choice fills the card's content width and splits it by its labels' widths.
        var fullChoice = Visible<RadioButton>("show.ringAndNumber")!; var ringChoice = Visible<RadioButton>("show.ringOnly")!;
        var segmentTrack = (FrameworkElement)VisualTreeHelper.GetParent(VisualTreeHelper.GetParent(fullChoice));
        var segmentRow = (FrameworkElement)VisualTreeHelper.GetParent(VisualTreeHelper.GetParent(segmentTrack));
        Check(Math.Abs(segmentTrack.ActualWidth - (segmentRow.ActualWidth - 28)) < 1 && fullChoice.ActualWidth > ringChoice.ActualWidth,
            $"Display choices fill the card's width and split it by their labels ({segmentTrack.ActualWidth:0.#} of {segmentRow.ActualWidth:0.#})");
        // Menus sit at the row's end at their full width, inside the card. The card is rebuilt on each
        // edit, so measure against its current Show row.
        bool MenusFit(params string[] keys)
        {
            DependencyObject row = Visible<RadioButton>("show.ringAndNumber")!;
            for (int level = 0; level < 4; level++) row = VisualTreeHelper.GetParent(row);
            var line = (FrameworkElement)row;
            // A squeezed menu keeps only its 36-wide chevron; the shortest name ("7 天") needs about 60.
            return keys.All(key => Visible<ComboBox>(key) is { } menu && menu.ActualWidth > 44
                && menu.TranslatePoint(new Point(menu.ActualWidth, 0), line).X <= line.ActualWidth - 13);
        }
        Check(MenusFit("service.0"), "The service menu shows its name beside the title, inside the card");
        await Capture("track.one", "single");
        await Capture("lowColor.true", "bottom");
        await Pick("numberFrom", "alternate", () => Saved().Quotas[id].NumberFrom == "alternate");
        var projected = await engine.ReadAsync(session.Current, language, providers, context);
        var component = projected.Components.Single(c => c.Id == id);
        Check(component.Quota is { RingStyle: "split", Rings.Length: 2, DimOrder.Length: 2 } &&
            component.Entries.Select(entry => entry.Reading).SequenceEqual(component.Quota.DimOrder!) &&
            component.Quota.Rings.Select(r => r.Remaining).SequenceEqual(new double?[] { 62, 43 }),
            "The Codex preview uses its five-hour upper arc and weekly lower arc in reading order");
        CheckRingTrack();
        CheckSplitBreaks();
        CheckRingLink(component.Quota!);
        await Pick("number", "pace", () => Saved().Quotas[id].Number == "pace");
        await Pick("track", "two", () => Saved().Quotas[id].Second != null);
        Check(Visible<ComboBox>("period.0")?.Items.Count == 2, "A dual-service windowed row offers both periods");
        Check(AutomationProperties.GetName(Visible<ComboBox>("service.0")!) == ui.Text("layout.quota_component.outer") &&
            AutomationProperties.GetName(Visible<ComboBox>("service.1")!) == ui.Text("layout.quota_component.inner"),
            "The two service rows name their outer and inner rings");
        string other = Saved().Quotas[id].Second!.Provider;
        await Service(0, other);
        Check(Saved().Quotas[id].Second!.Provider == "codex", "Choosing the other service swaps both rows");
        Select(Visible<ComboBox>("period.1")!, "5h");
        await Until(() => Ready() && Saved().Quotas[id].Second!.Period == "5h");
        var swapped = Saved().Quotas[id].First;
        Check(Visible<TextBlock>("hint") == null
            && Shows(Name(other) + " " + Period(swapped.Period) + " · " + Name("codex") + " " + Period("5h")),
            "Two services sum up each service with its period and show no one-service hint");
        await Capture("track.two", "dual");
        Check(MenusFit("service.0", "period.0", "service.1", "period.1"), "Each ring's service and period menus show their names inside the card");
        var dual = await engine.ReadAsync(session.Current, language, providers, context);
        Check(dual.Components.Single(c => c.Id == id).Quota is { RingStyle: "concentric", Rings.Length: 2 },
            "Two windowed services draw concentric rings");
        await Pick("show", "numberOnly", () => Saved().Quotas[id].Show == "numberOnly");
        Check(AutomationProperties.GetName(Visible<ComboBox>("service.0")!) == ui.Text("layout.quota_component.service1")
            && AutomationProperties.GetName(Visible<ComboBox>("service.1")!) == ui.Text("layout.quota_component.service2"),
            "Number-only rows identify each service by position");
        var off = projected.QuotaServices.First(service => !service.Enabled);
        string offLabel = ui.Text("layout.quota_component.disabled_name").Replace("%@", off.Name);
        Check(Visible<ComboBox>("service.1")!.Items.Cast<ComboBoxItem>().Any(item => Equals(item.Content, offLabel)), "Menus mark disabled services");
        await Service(1, off.Provider);
        string Disabled(CompactQuotaService service) => Q("disabled").Replace("%1$@", service.Name).Replace("%2$@", service.Name);
        var partial = await engine.ReadAsync(session.Current, language, providers, context);
        var kept = partial.QuotaServices.Single(service => service.Provider == Saved().Quotas[id].First.Provider);
        Check(partial.Leading.Concat(partial.Trailing).Contains(id) && partial.Components.Single(c => c.Id == id) is { Available: true, Visible: true }
            && kept is { Enabled: true, Windowed: true } && !Shows(Disabled(off))
            && Shows(kept.Periods.Length == 0 ? kept.Name : kept.Name + " · " + string.Join(" + ", kept.Periods.Select(Period))),
            "With one of two services off, the bar and the card's summary show the other one alone");
        var alsoOff = partial.QuotaServices.First(service => !service.Enabled && service.Provider != off.Provider);
        await Service(0, alsoOff.Provider);
        var hidden = await engine.ReadAsync(session.Current, language, providers, context);
        Check(!hidden.Leading.Concat(hidden.Trailing).Contains(id) && hidden.QuotaIds.Contains(id) && Shows(Disabled(off)) && Shows(Disabled(alsoOff)),
            "With both services off, the services stay selected and the card explains why the bar hides the component");
        await Pick("track", "one", () => Saved().Quotas[id].Second == null);
        await Service(0, "workbuddy");
        var creditBar = Visible<ComboBox>("creditBar.workbuddy");
        Check(creditBar != null && Equals(creditBar.SelectedValue, session.Current.Credits("workbuddy").Bar)
            && Shows(Name("workbuddy") + " · " + ui.Text("credits.option.bar")), "A credits service offers its bar figure in the quota card");
        Select(creditBar!, "monthlyRemaining");
        await Until(() => Ready() && session.Current.Credits("workbuddy").Bar == "monthlyRemaining"
            && Equals(Visible<ComboBox>("creditBar.workbuddy")?.SelectedValue, "monthlyRemaining"));
        await Service(0, "deepseek");
        Check(Visible<ComboBox>("creditBar.workbuddy") == null, "Only credits services offer a bar figure");
        Check(Visible<RadioButton>("number.pace") == null && Visible<RadioButton>("numberFrom.first") == null, "A wallet number has no metric or period picker");
        Check(Saved().Quotas[id].Show == "numberOnly" && Visible<TextBlock>("hint")?.Text == Q("hint.budget")
            && Shows(Name("deepseek") + " · " + ui.Text("deepseek.mode.balance")),
            "A number-only DeepSeek service sums up as its balance and explains the budget ring");
        await Pick("paceTick", "false", () => Saved().Shared?.PaceTick == false);
        await Pick("lowColor", "false", () => Saved().Shared?.LowColor == false);
        Invoke(Find<Button>(window, "compact.inspector.toggle"));
        await Until(() => Ready() && !Saved().Quotas.ContainsKey(id));
        Check(Visible<RadioButton>("paceTick.false")?.IsChecked == true && Visible<RadioButton>("lowColor.false")?.IsChecked == true,
            "Removing the selected quota opens the surviving instance with the same shared choices");
        return 1;
    }

    private static void CheckRingLink(CompactQuotaDrawing drawing)
    {
        var glyph = new CompactQuotaGlyph();
        var text = new AlternatingQuotaText();
        text.Update([("codex", "62%"), ("codex", "43%")], false);
        foreach (string style in new[] { "split", "concentric" })
        {
            glyph.Update(drawing with { RingStyle = style, Rings = drawing.Rings.Select(r => r with { Time = null, Dimmed = false }).ToArray() }, 20, text);
            foreach (double first in new[] { 1.0, .5, 0.0 })
            {
                text.Layer(0)!.Opacity = first; text.Layer(1)!.Opacity = 1 - first;
                var paints = DrawingInspection.Render(glyph, 20, 20);
                double outer = .42 + .58 * first, inner = .42 + .58 * (1 - first);
                Check(paints.Select(p => p.Opacity).Zip(new[] { outer, outer, inner, inner }).All(pair => Math.Abs(pair.First - pair.Second) < .001)
                    && paints.Count == 4, "Both ring opacities follow the text through the fade");
            }
        }
    }

    private static void CheckRingTrack()
    {
        var glyph = new CompactQuotaGlyph();
        IReadOnlyList<DrawingInspection.Paint> Draw(double? remaining, bool exhausted = false, double? time = null)
        {
            var ring = new CompactRing("codex", remaining, false, Time: time, Exhausted: exhausted);
            glyph.Update(new([ring], "single", null), 20);
            return DrawingInspection.Render(glyph, 20, 20);
        }
        var track = Draw(null, time: 0.5).Single();
        Check(track.Opacity == 0.5 && track.Drawing is GeometryDrawing { Pen.DashStyle.Dashes.Count: > 0 },
            "An unknown percentage draws one dimmed dashed track even when a time is supplied");
        Check(Draw(0.5).Count == 2 && Draw(0.4, exhausted: true).Count == 1 && Draw(0).Count == 1,
            "A positive reading draws a fill only while the quota has not been exhausted");
    }

    private static void CheckSplitBreaks()
    {
        // The collapsed bar and taskbar share this drawing. As on the Mac, each break leaves 2 of clear space
        // between the round caps, so the endpoint chord is one stroke (2.1) plus 2, centered on 342° and 198°.
        var glyph = new CompactQuotaGlyph();
        CompactRing Ring() => new("codex", 50, false, Time: 0.5);
        glyph.Update(new([Ring(), Ring()], "split", null), 20);
        var shapes = DrawingInspection.Render(glyph, 20, 20).Select(p => p.Drawing).OfType<GeometryDrawing>().ToArray();
        var centre = new Point(10, 10);
        (Point Start, Point End) Ends(Geometry geometry)
        {
            // An open, unfilled stroke: read its figure directly, since flattening keeps only filled area.
            var figure = PathGeometry.CreateFromGeometry(geometry).Figures[0];
            return (figure.StartPoint, figure.Segments[^1] switch
            {
                ArcSegment arc => arc.Point, LineSegment line => line.Point, PolyLineSegment poly => poly.Points[^1],
                BezierSegment curve => curve.Point3, PolyBezierSegment curves => curves.Points[^1],
                var other => throw new InvalidOperationException("Unexpected arc segment " + other.GetType().Name)
            });
        }
        static double Angle(Point a, Point b, Point centre) =>
            (Math.Atan2((a.Y + b.Y) / 2 - centre.Y, (a.X + b.X) / 2 - centre.X) * 180 / Math.PI + 360) % 360;
        var arcs = shapes.Where(s => s.Geometry is StreamGeometry).ToArray();
        var ticks = shapes.Where(s => s.Geometry is LineGeometry).Select(s => (LineGeometry)s.Geometry).ToArray();
        Check(arcs.Length == 4 && ticks.Length == 2, "Each split window draws a track, a fill and a time tick");
        if (arcs.Length != 4) return;
        var (top, bottom) = (Ends(arcs[0].Geometry), Ends(arcs[2].Geometry));
        double right = (top.End - bottom.Start).Length, left = (bottom.End - top.Start).Length;
        Check(Math.Abs(right - 4.1) < .01 && Math.Abs(left - 4.1) < .01,
            $"Both split-ring breaks leave 2 of clear space between round caps ({right:0.###}, {left:0.###})");
        Check(Math.Abs(Angle(top.End, bottom.Start, centre) - 342) < .05 && Math.Abs(Angle(bottom.End, top.Start, centre) - 198) < .05,
            "The split-ring breaks stay centered on the panel's 342° and 198°");
        Check(ticks.All(t => Math.Abs((t.StartPoint - centre).Length - 6.6) < .01 && Math.Abs((t.EndPoint - centre).Length - 9.4) < .01),
            "The split-ring time ticks run from radius 6.6 to 9.4");
    }

    private static void PaleText(DependencyObject root, string where)
    {
        var pale = SelfAndDescendants(root).OfType<TextBlock>().Where(text => text.IsVisible && !string.IsNullOrWhiteSpace(text.Text)
            && text.Foreground is SolidColorBrush { Color: { A: > 100, R: > 190, G: > 190, B: > 190 } }).Select(text => text.Text).ToArray();
        Check(pale.Length == 0, where + " keeps no white text: " + string.Join(" | ", pale));
    }
    private static Point Centre(FrameworkElement element, Visual relative) => element.TranslatePoint(new Point(element.ActualWidth / 2, element.ActualHeight / 2), (UIElement)relative);
    private static T Find<T>(DependencyObject root, string id) where T : DependencyObject
        => SelfAndDescendants(root).OfType<T>().First(value => AutomationProperties.GetAutomationId(value) == id);
    private static void Invoke(Button value) => ((IInvokeProvider)new ButtonAutomationPeer(value).GetPattern(PatternInterface.Invoke)).Invoke();
    private static void Toggle(CheckBox value) => ((IToggleProvider)new CheckBoxAutomationPeer(value).GetPattern(PatternInterface.Toggle)).Toggle();
    private static void Select(RadioButton value) => ((ISelectionItemProvider)new RadioButtonAutomationPeer(value).GetPattern(PatternInterface.SelectionItem)).Select();
    private static void Select(ComboBox value, string selection)
    {
        value.SelectedItem = value.Items.Cast<ComboBoxItem>().Single(item => (string)item.Tag == selection);
    }
    private static bool PressKey(Window window, UIElement target, Key key)
    {
        var input = new KeyEventArgs(Keyboard.PrimaryDevice, PresentationSource.FromVisual(window), Environment.TickCount, key) { RoutedEvent = Keyboard.KeyDownEvent };
        target.RaiseEvent(input); return input.Handled;
    }
    private static Task Until(Func<bool> condition, [System.Runtime.CompilerServices.CallerArgumentExpression(nameof(condition))] string expected = "")
        => PresentationWait.UntilAsync(condition, "The compact editor did not reach " + expected, TimeSpan.FromSeconds(20));
    private static async Task Pump() { await Task.Delay(30); await Application.Current.Dispatcher.InvokeAsync(() => { }, DispatcherPriority.ApplicationIdle); }
    private static void Check(bool condition, string message) { if (!condition) throw new InvalidOperationException(message); }
    private sealed class Startup : IStartupRegistration { public StartupRegistrationState Read() => new(false, true); public bool Set(bool enabled) => true; }
}
