using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Automation.Provider;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using CodexPacer.Windows;

internal static class DeepSeekSoloChecks
{
    internal static async Task Run(string language, bool motion, string output)
    {
        if (!motion) await Dollars(language);
        CultureInfo before = CultureInfo.CurrentUICulture;
        CultureInfo.CurrentUICulture = CultureInfo.GetCultureInfo(language);
        await using var engine = new EngineClient();
        var island = new IslandWindow(engine, true, language == "zh-Hans", animationOverride: motion) { IsHitTestVisible = false, ShowActivated = false };
        var ui = UiText.For(language == "zh-Hans");
        try
        {
            island.Show();
            await engine.StartAsync(Path.Combine(AppContext.BaseDirectory, "Engine/PacerEngine.exe"), true, language, referenceFixture: true);
            await PresentationWait.CommandSnapshotAsync(engine, "configure", new { enabledProviders = new[] { "deepseek" } });
            await PresentationWait.UntilAsync(() => engine.LatestSnapshot?.Wallet?.Balance != null
                && engine.LatestSnapshot.DeepseekConnection?.Refreshing == false,
                "The solo fixture must receive its completed demo wallet");
            island.Reveal(); await island.SynchronizeExpansionAsync(); await island.WaitForPresentationAsync(); await Pump();
            var view = Descendants(island).OfType<DeepSeekSoloView>().Single();
            var wallet = engine.LatestSnapshot!.Wallet!;
            Check(Descendants(view).OfType<QuotaDial>().Single().ActualWidth == 132, "DeepSeek alone must use the original 132-point time dial");
            // The automatic layout keeps the panel as it was: the spend in the day dial's
            // column, and the week as its own block joined under the dial.
            Check(Descendants(view).OfType<DeepSeekSpeedView>().Count() == 1 && Descendants(view).OfType<DeepSeekDistributionView>().Count() == 1
                && !Descendants(view).OfType<DeepSeekWeekView>().Any() && Descendants(island).OfType<DeepSeekWeekView>().Count() == 1,
                "The actual shared engine fixture must expose speed, spend beside the dial and the week as its own block");
            var weekView = Descendants(island).OfType<DeepSeekWeekView>().Single();
            Check(Descendants(island).OfType<DeepSeekWeekPlot>().Single().ActualHeight == 44 && Descendants(view).OfType<DeepSeekSpeedPlot>().Single().ActualHeight == 22,
                "The original chart heights must remain 44 and 22 points");
            Check(UIElementAutomationPeer.CreatePeerForElement(Descendants(view).OfType<DeepSeekSpeedView>().Single()).GetName() == wallet.Solo!.Speed!.AccessibilityLabel
                && UIElementAutomationPeer.CreatePeerForElement(weekView).GetName() == wallet.Solo.Week!.AccessibilityLabel,
                "Charts must expose their actual shared readings once to accessibility");
            CheckBounds(view);
            Check(Descendants(island).OfType<ScrollViewer>().First().ScrollableHeight < .1,
                "A naturally fitted solo panel must not introduce a scrollbar for a fractional text line");
            island.CapturePreview(Path.Combine(output, "deepseek-solo-" + language + (motion ? "-motion" : "-reduced") + ".png"));
            string[] titles = wallet.Solo!.Distribution!.Parts.Where(part => !part.Elsewhere && part.Opacity >= .6).Select(part => part.Title).ToArray();
            await PresentationWait.CommandSnapshotAsync(engine, "configure", new { hideProjects = true });
            await island.WaitForPresentationAsync();
            Check(!Descendants(island).OfType<TextBlock>().Any(text => titles.Contains(text.Text))
                && titles.All(title => !JsonSerializer.Serialize(engine.LatestSnapshot).Contains(title, StringComparison.Ordinal)),
                "Changing privacy must remove every task name from the live solo panel and snapshot");
            island.ApplyPreferences(new DesktopPreferences { IslandAppearance = "classic", ExpandedQuotaStyle = "classic" }); await island.WaitForPresentationAsync();
            Check(Descendants(island).OfType<DeepSeekSoloView>().Count() == 1 && Descendants(island).OfType<QuotaDial>().Single().ActualWidth == 132,
                "The original DeepSeek solo exception applies in both dashboard styles");
            if (!motion) await States(wallet, ui, language, output);
            await PresentationWait.CommandSnapshotAsync(engine, "configure", new { enabledProviders = new[] { "codex", "claude", "deepseek" }, hideProjects = false });
            island.ApplyPreferences(new DesktopPreferences { IslandAppearance = "classic" }); await island.WaitForPresentationAsync();
            Check(!Descendants(island).OfType<DeepSeekSoloView>().Any() && Descendants(island).OfType<QuotaDial>().Count() == 3
                && island.LogicalTarget.Height == 438 + PresentationWait.ResetCapsule(island).Height,
                "Returning to all providers must restore the original compact quota row, with Codex's reset capsule, without stale solo height");
            Console.WriteLine("PASS DeepSeek solo " + language + (motion ? "-motion" : "-reduced") + ": real engine routing, 132-point dial, charts, privacy, classic exception and multi-provider restore");
        }
        finally { island.StopPresentation(); island.AllowClose = true; island.Close(); CultureInfo.CurrentUICulture = before; }
    }
    private static async Task Dollars(string language)
    {
        await using var engine = new EngineClient();
        var settings = new DesktopPreferences { DeepSeekLowBalanceLineUSD = 90,
            ProviderModes = new() { ["codex"] = "disabled", ["claude"] = "disabled", ["deepseek"] = "enabled" } };
        var island = new IslandWindow(engine, true, language == "zh-Hans", animationOverride: false)
            { IsHitTestVisible = false, ShowActivated = false };
        try
        {
            island.ApplyPreferences(settings);
            island.Show();
            await engine.StartAsync(Path.Combine(AppContext.BaseDirectory, "Engine/PacerEngine.exe"), true, language,
                settings.EngineConfiguration(), referenceFixture: true, demoUSD: true);
            await PresentationWait.UntilAsync(() => engine.LatestSnapshot?.Wallet is { Currency: "usd", Symbol: "$", Balance: 86.4 } &&
                engine.LatestSnapshot?.DeepseekConnection?.Refreshing == false, "The dollar demo must publish its funded wallet");
            island.Reveal(); await island.SynchronizeExpansionAsync(); await island.WaitForPresentationAsync(); await Pump();
            var snapshot = engine.LatestSnapshot!;
            var wallet = snapshot.Wallet!;
            Check(wallet.Compact == "$86" && island.CompactQuotas(false).Any(q => q.Numbers.ShownText == "$86") &&
                island.CompactQuotas(true).Any(q => Descendants(q).OfType<TextBlock>().Any(t => t.Text == "$")),
                "The horizontal balance and the strip unit both show dollars");
            var dial = Descendants(island).OfType<QuotaDial>().Single();
            string face = string.Concat(HistoryGallery.Drawings(VisualTreeHelper.GetDrawing(dial)!).OfType<GlyphRunDrawing>()
                .Select(d => new string(d.GlyphRun.Characters.ToArray())));
            Check(face.Contains("$86.40") && dial.AccessibleName.Contains("$86.40") && wallet.Settings?.BalanceText == "$86.40" &&
                wallet.Solo?.TodayText.StartsWith("$", StringComparison.Ordinal) == true, "Dollar dial, balance and daily spend");
            var preview = new PanelRowPreview(UiText.For(language == "zh-Hans"));
            preview.Update(PanelOptions.Default, wallet.CurrencySymbol);
            Check(Descendants(preview.Root).OfType<TextBlock>().Any(t => t.Text == "$0.12"), "Panel sample uses the wallet symbol");
            var warnings = (CompactWarningsView)island.FindName("WarningGlyphs");
            Check(wallet.Alert is { Kind: "lowBalance", Label: "$" } &&
                Descendants(warnings).OfType<TextBlock>().Any(t => t.Text == "$" && t.FontSize == 9.5),
                "The dollar low line drives the actual wallet badge");
            var row = snapshot.Presentation!.Rows.Single(r => r.Provider == "deepseek");
            Check(row.Cost is { Length: 7 } cost && cost.StartsWith("≈$0.", StringComparison.Ordinal) &&
                snapshot.Tasks.Any(t => t.Provider == "deepseek" && t.TurnCostUSD is > 0 and < .10),
                "The engine supplies a three-decimal dollar estimate for the demo turn");
            var spike = settings with { DeepSeekLowBalanceLineUSD = null, DeepSeekSpikeLimitUSD = .01 };
            await PresentationWait.CommandSnapshotAsync(engine, "configure", spike.EngineConfiguration());
            await island.WaitForPresentationAsync();
            string label = UiText.For(language == "zh-Hans").Text("warning.label.spike_usd");
            Check(engine.LatestSnapshot?.Wallet?.Alert?.Kind == "spike" &&
                Descendants(warnings).OfType<TextBlock>().Any(t => t.Text == label), "The spike badge follows the wallet and language");
            await PresentationWait.CommandSnapshotAsync(engine, "configure", (settings with { DeepSeekBalanceSource = "apiKey" }).EngineConfiguration());
            await PresentationWait.UntilAsync(() => engine.LatestSnapshot?.DeepseekConnection is { Mode: "apiKey", Refreshing: false },
                "The dollar demo must switch to API mode");
            await engine.SendAsync("saveDeepSeekKey", new { balanceContext = engine.LatestSnapshot!.DeepseekConnection!.Context,
                deepseekKey = "sk-synthetic-demo-dollar-key-0000" });
            await PresentationWait.UntilAsync(() => engine.LatestSnapshot?.DeepseekConnection?.HasKey == true &&
                engine.LatestSnapshot?.Wallet?.Settings?.BalanceText == "$86.40", "The demo API wallet must also use dollars");
        }
        finally { island.StopPresentation(); island.AllowClose = true; island.Close(); }
    }

    private static async Task States(EngineWallet original, UiText ui, string language, string output)
    {
        var solo = original.Solo!;
        // The dial's own view: the week and, beside a budget, the spend are blocks of their own.
        var fixtures = new List<(string Name, EngineWallet Wallet, bool SpendBeside)>
        {
            ("quiet", original with { Solo = solo with { Speed = null, Distribution = null, Week = null } }, true),
            ("simple", original, false),
            ("detailed", original, true),
            ("daily", original with { Solo = solo with { Budgets = new[] { Budget("day", false, ui) } } }, true),
            ("dual", original with { Solo = solo with { Budgets = new[] { Budget("day", false, ui), Budget("week", false, ui) } } }, true),
            ("exceeded", original with { Solo = solo with { Budgets = new[] { Budget("day", true, ui) } } }, true)
        };
        var measurements = new List<object>();
        foreach (var (name, wallet, spendBeside) in fixtures)
        {
            int opened = 0;
            var view = new DeepSeekSoloView(wallet, ui, spendBeside, () => opened++);
            bool detailed = spendBeside && wallet.Solo!.Budgets.Count == 0;
            Check(!Descendants(view).OfType<DeepSeekWeekView>().Any(), "The week is a block of its own, never inside the dial's view");
            Check(Descendants(view).OfType<DeepSeekDistributionView>().Count() == (detailed && wallet.Solo!.Distribution != null ? 1 : 0),
                "Today's spend joins only the day dial's column");
            var host = new Grid { Background = Brushes.Black }; var panel = new Border { Width = 392, VerticalAlignment = VerticalAlignment.Top, HorizontalAlignment = HorizontalAlignment.Left, Margin = new Thickness(10), Child = view }; host.Children.Add(panel);
            var window = new Window { Width = 412, Height = 360, Content = host, WindowStyle = WindowStyle.None, ResizeMode = ResizeMode.NoResize, ShowActivated = false, ShowInTaskbar = false, IsHitTestVisible = false };
            try
            {
                window.Show(); await Pump(); view.UpdateLayout(); CheckBounds(view);
                bool budget = wallet.Solo!.Budgets.Count > 0;
                Check(Descendants(view).OfType<DeepSeekBudgetDial>().Count() == (budget ? 1 : 0) && Descendants(view).OfType<QuotaDial>().Count() == (budget ? 0 : 1), "A budget replaces the price dial without stacking both faces");
                if (name == "quiet") Check(!Descendants(view).OfType<DeepSeekSpeedView>().Any() && !Descendants(view).OfType<DeepSeekDistributionView>().Any() && !Descendants(view).OfType<DeepSeekWeekView>().Any(), "A quiet day must omit inactive sections");
                if (name == "simple") Check(Descendants(view).OfType<DeepSeekSpeedView>().Any() && !Descendants(view).OfType<DeepSeekDistributionView>().Any() && !Descendants(view).OfType<DeepSeekWeekView>().Any(), "The original simple panel keeps speed while omitting distribution and history");
                if (detailed && wallet.Solo!.Distribution != null)
                {
                    var link = Descendants(view).OfType<Button>().Single(value => AutomationProperties.GetAutomationId(value) == "deepseek.usage");
                    Check(new ButtonAutomationPeer(link).GetName() == wallet.Solo.Distribution.UsageTitle, "The usage link needs the original accessible action name");
                    ((IInvokeProvider)new ButtonAutomationPeer(link).GetPattern(PatternInterface.Invoke)).Invoke(); await Pump();
                    Check(opened == 1, "The information mark must invoke the usage action exactly once");
                }
                if (budget)
                {
                    Check(UIElementAutomationPeer.CreatePeerForElement(Descendants(view).OfType<DeepSeekBudgetDial>().Single()).GetName().Contains(wallet.Solo.Budgets[0].Whole + wallet.Solo.Budgets[0].Cents), "Budget accessibility must include the actual money remaining");
                    var compact = new DeepSeekQuotaCell(wallet with { Dial = wallet.Dial! with { StaleCaption = true } }, ui, 88);
                    compact.Measure(new Size(120, double.PositiveInfinity)); compact.Arrange(new Rect(0, 0, 120, compact.DesiredSize.Height));
                    Check(compact.Face.Children.Count == 1 && compact.Face.Children[0] is DeepSeekBudgetDial && compact.ToolTip == null && System.Windows.Automation.AutomationProperties.GetHelpText(compact).Contains(wallet.Solo.Budgets[0].Help),
                        "The compact provider cell must switch to the same budget and its help, including while the unrelated account balance is stale");
                    Check(!UIElementAutomationPeer.CreatePeerForElement(compact.Children.OfType<QuotaReadingHost>().Single()).GetName().Contains(ui.Text("common.not_updated")),
                        "A live local budget caption must not announce the stale account balance");
                }
                var bitmap = new RenderTargetBitmap(412, 360, 96, 96, PixelFormats.Pbgra32); bitmap.Render(host);
                var png = new PngBitmapEncoder(); png.Frames.Add(BitmapFrame.Create(bitmap)); using var stream = File.Create(Path.Combine(output, "deepseek-solo-state-" + name + "-" + language + ".png")); png.Save(stream);
                measurements.Add(new { name, contentWidth = 392, contentHeight = view.ActualHeight + 4, dpi = VisualTreeHelper.GetDpi(window).PixelsPerInchX, acceptance = "pending" });
            }
            finally { window.Close(); }
        }
        File.WriteAllText(Path.Combine(output, "deepseek-solo-states-" + language + ".json"), JsonSerializer.Serialize(measurements, new JsonSerializerOptions { WriteIndented = true }));
    }
    private static DeepSeekBudgetPresentation Budget(string kind, bool exceeded, UiText ui) => new(kind, ui.Text("deepseek.budget." + kind), exceeded ? 0 : .6, .5,
        exceeded ? 0 : 120, exceeded ? "0%" : "120%", exceeded ? null : "spare", exceeded ? null : ui.Text("quota.verdict.spare"), exceeded, false,
        exceeded ? "−¥3" : "¥64", ".20", "2h 10m", ui.Text(kind == "day" ? "deepseek.reset_day" : "deepseek.reset_week"),
        exceeded ? ui.Text("deepseek.over") + " ¥3.20" : null, exceeded, "Synthetic " + kind + " budget", "¥13.20 / ¥10");
    private static void CheckBounds(DeepSeekSoloView view)
    {
        foreach (var child in Descendants(view).OfType<FrameworkElement>().Where(value => value is DeepSeekSpeedView or DeepSeekDistributionView or DeepSeekWeekView or DeepSeekBudgetDetails))
        {
            var point = child.TranslatePoint(new Point(), view);
            Check(point.X >= -.1 && point.X + child.ActualWidth <= view.ActualWidth + .1 && point.Y + child.ActualHeight <= view.ActualHeight + .1,
                $"The {child.GetType().Name} must fit its measured solo column: {point}, {child.ActualWidth}×{child.ActualHeight}, root {view.ActualWidth}×{view.ActualHeight}");
        }
    }
    private static async Task Pump() => await Dispatcher.Yield(DispatcherPriority.ContextIdle);
    private static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
}
