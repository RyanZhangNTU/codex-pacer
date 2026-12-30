using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using static CodexPacer.Windows.HistoryControls;
using static CodexPacer.Windows.HistoryPageParts;

namespace CodexPacer.Windows;

internal sealed partial class HistoryQuotaPage
{
    private readonly Dictionary<string, BalanceView> balanceViews = new();

    private void UpdateBalances(EngineSnapshot? snapshot, HashSet<string> wallets, HashSet<string> credits)
    {
        var providers = wallets.Union(credits).ToArray();
        foreach (var key in balanceViews.Keys.Except(providers).ToArray()) balanceViews.Remove(key);
        List<FrameworkElement> rows = [];
        foreach (var provider in providers)
        {
            bool wallet = wallets.Contains(provider);
            if (!balanceViews.TryGetValue(provider, out var view))
            {
                view = new(this, provider, wallet);
                balanceViews[provider] = view;
            }
            var module = snapshot?.Modules?.FirstOrDefault(m => m.Provider == provider);
            var accountCredits = snapshot?.AccountCredits?.FirstOrDefault(c => c.Provider == provider);
            view.Update(provider == "deepseek" ? snapshot?.Wallet : null, module?.Week, accountCredits, module?.Account, provider == SelectedProvider);
            rows.Add(view.Panel);
        }
        ArrangeRows(balances, rows);
    }

    private sealed class BalanceView
    {
        private readonly HistoryQuotaPage page;
        private readonly string provider, prefix;
        private readonly bool wallet;
        private readonly TextBlock freshness = Note(""), amount = Value("", 20);
        private readonly Border credits = new(), chart = new();
        private readonly Expander disclosure = new();
        private readonly Button settings;
        private DeepSeekWeekPresentation? week;
        private HarnessCreditsPresentation? last;
        private bool stale;
        private HistoryPalette? palette;
        internal FrameworkElement Panel { get; }

        internal BalanceView(HistoryQuotaPage page, string provider, bool wallet)
        {
            this.page = page;
            this.provider = provider;
            this.wallet = wallet;
            prefix = Prefix + provider + ".";
            string title = wallet ? page.Host.Ui.Text("deepseek.section.balance") : page.Labels.Text("credits");
            string label = wallet ? page.Labels.Text("wallet") : page.Host.Ui.Text("panel.block.deepseekWeek");
            Identify(disclosure, prefix + "history", label);
            disclosure.SetResourceReference(StyleProperty, "SettingsCompactDisclosure");
            disclosure.Header = label;
            disclosure.Expanded += (_, _) => UpdateDisclosure();
            disclosure.Collapsed += (_, _) => UpdateDisclosure();
            settings = Identify(new Button { HorizontalAlignment = HorizontalAlignment.Left,
                Content = page.Host.Ui.Text("common.open_settings") }, prefix + "settings", page.Host.Ui.Text("common.open_settings"));
            settings.SetResourceReference(StyleProperty, "SettingsLink");
            settings.Click += async (_, _) => await page.Host.OpenPane(provider);
            var summary = wallet ? (FrameworkElement)amount : Stack(4, credits, settings);
            Panel = Identify(page.kit.Section(title, Card(summary, disclosure, chart), trailing: freshness), prefix + "balance");
            UpdateDisclosure();
        }

        private void UpdateDisclosure()
        {
            bool show = disclosure.IsExpanded && week != null;
            disclosure.Tag = show ? null : week?.Title;
            chart.Visibility = show ? Visibility.Visible : Visibility.Collapsed;
            if (chart.Child is DeepSeekWeekView view)
            {
                AutomationProperties.SetName(view, show ? week!.AccessibilityLabel : "");
                AutomationProperties.SetHelpText(view, show ? string.Join(", ", week!.Days.Select(d => d.Help)) : "");
            }
        }

        internal void Update(EngineWallet? value, DeepSeekWeekPresentation? history, EngineAccountCredits? accountCredits,
            EngineStatusRow? status, bool selected)
        {
            if (!selected && Panel.Visibility == Visibility.Visible) disclosure.IsExpanded = false;
            Panel.Visibility = selected ? Visibility.Visible : Visibility.Collapsed;
            if (wallet)
            {
                freshness.Text = value?.Dial?.Freshness ?? "";
                amount.Text = value?.Balance is not double n ? "—" : value.Settings?.BalanceText ??
                    (n < 1000 ? page.Format.Money(Math.Max(0, n), value.CurrencySymbol) : value.CurrencySymbol + page.Format.Fixed(n / 1000, 1) + "k");
                history = value?.Solo?.Week ?? history;
            }
            else if (selected) UpdateCredits(accountCredits, status);
            if (history is not { Days.Count: >= 2 })
            {
                chart.Child = null;
                week = null;
                disclosure.IsExpanded = false;
                UpdateDisclosure();
                disclosure.Visibility = Visibility.Collapsed;
                return;
            }
            disclosure.Visibility = Visibility.Visible;
            if (week != null && (week with { Days = history.Days }) == history && week.Days.SequenceEqual(history.Days)) return;
            week = history;
            chart.Child = new DeepSeekWeekView(history, provider, prefix + "week");
            UpdateDisclosure();
        }

        private void UpdateCredits(EngineAccountCredits? accountCredits, EngineStatusRow? status)
        {
            var ui = page.Host.Ui;
            var presentation = accountCredits?.Presentation;
            settings.Visibility = presentation == null ? Visibility.Visible : Visibility.Collapsed;
            if (presentation == null)
            {
                last = null;
                freshness.Text = "";
                string fallback = accountCredits?.Credits.State switch
                {
                    "reading" => "reading", "unavailable" => "unavailable", _ => "sign_in"
                };
                string text = accountCredits?.Credits.Remaining is double remaining ? HarnessAccountCard.AvailableText(ui, remaining)
                    : status?.Text ?? ui.Text("harness.account." + fallback);
                if (credits.Child is not TextBlock old || old.Text != text)
                    credits.Child = Text(text);
                return;
            }
            var p = new HistoryPalette(page);
            if (last != null && stale == accountCredits!.Stale && last.Dial == presentation.Dial &&
                last.Plan == presentation.Plan && last.Lines.SequenceEqual(presentation.Lines) && palette != null &&
                p.Dark == palette.Dark && p.HighContrast == palette.HighContrast && p.Accent == palette.Accent) return;
            last = presentation;
            palette = p;
            stale = accountCredits!.Stale;
            freshness.Text = stale ? ui.Text("common.not_updated") : "";
            var tint = p.Service(provider);
            var dial = new QuotaDial(provider, null, null, dialSize: 104, credits: presentation.Dial,
                creditsText: ui, creditsStale: stale, ink: new(p.Primary, p.Secondary, p.Warning, p.Grid, p.Card, tint))
                { Width = 104, Height = 104 };
            Identify(dial, prefix + "dial", presentation.Dial.AccessibilityLabel);
            var lines = HarnessAccountCard.Lines(presentation, provider, false, prefix + "line.", tint);
            lines.VerticalAlignment = VerticalAlignment.Center;
            credits.Child = Row(20, 1, dial, lines);
        }
    }
}

internal sealed partial class DeepSeekWeekView
{
    internal DeepSeekWeekView(DeepSeekWeekPresentation data, string provider, string id)
    {
        Identify(this, id, data.AccessibilityLabel);
        Children.Add(Row(8, 0, Text(data.Title, 11.5, true, FontWeights.SemiBold), Note(data.LineText ?? "")));
        Children.Add(new HistoryDecoration((dc, p, box) =>
        {
            double step = box.Width / data.Days.Count;
            var ink = p.Service(provider);
            for (int i = 0; i < data.Days.Count; i++)
            {
                var day = data.Days[i];
                double within = day.WithinFraction * 44, over = day.OverFraction * 44, x = (i + .5) * step - 11;
                if (within >= .5) dc.DrawRoundedRectangle(HistoryPalette.Fade(ink, day.Today ? 1 : .5), null, new(x, 44 - within, 22, within), 2, 2);
                if (over >= .5) dc.DrawRoundedRectangle(HistoryPalette.Fade(p.Warning, day.Today ? .95 : .6), null,
                    new(x, 44 - (within >= .5 ? within : 0) - over, 22, over), 2, 2);
            }
            if (data.LineFraction is double fraction)
            {
                double y = (1 - fraction) * 44;
                dc.DrawLine(HistoryDrawing.Stroke(HistoryPalette.Fade(p.Secondary, .7), 1, new([3, 3], 0)), new(0, y), new(box.Width, y));
            }
        }) { Height = 44, Margin = new(0, 6, 0, 6) });
        var days = new System.Windows.Controls.Primitives.UniformGrid { Rows = 1 };
        foreach (var day in data.Days)
        {
            var label = Text(day.Label, 11.5, !day.Today, day.Today ? FontWeights.SemiBold : FontWeights.Normal);
            label.TextAlignment = TextAlignment.Center;
            days.Children.Add(label);
        }
        Children.Add(days);
    }
}
