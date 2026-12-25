using System;
using System.Linq;
using System.Text.Json;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;

namespace CodexPacer.Windows;

internal sealed partial class HistoryQuotaPage : HistoryPage
{
    private readonly StackPanel accounts = new(), weeks = new();
    private string? requested, headerKey, cycleKey, weeksKey;
    private bool showResets;
    private QuotaHistoryView? cycle;
    private HistoryQuotaReply? recorded;
    internal string? SelectedProvider { get; private set; }

    internal HistoryQuotaPage(IHistoryHost host, string? provider, bool showResets) : base(host, HistorySlot.Quota)
    {
        requested = provider;
        this.showResets = showResets;
        Children.Insert(0, accounts);
        Children.Insert(1, weeks);
    }

    internal void Select(string provider, bool resets = false)
    {
        requested = provider;
        showResets = resets;
        if (IsOpen) SnapshotChanged(Host.Snapshot);
    }

    protected override void OnOpen() => SnapshotChanged(Host.Snapshot);
    protected override void OnSourcesChanged()
    {
        headerKey = cycleKey = weeksKey = null;
        recorded = null;
        SnapshotChanged(Host.Snapshot);
    }

    protected override Task Load() => Read((client, token) => client.QuotaAsync(token), reply =>
    {
        recorded = reply;
        SnapshotChanged(Host.Snapshot);
        Body.Children.Clear();
        Body.Children.Add(HistoryControls.Note(Labels.Text("quota") + " · " + Format.Count(reply.Allowances.Length)));
    });

    internal override void SnapshotChanged(EngineSnapshot? snapshot)
    {
        if (!IsOpen) return;
        var providers = (snapshot?.QuotaDashboard?.Providers ?? []).Where(p => p.Provider != "deepseek").ToArray();
        bool deepSeek = Host.EnabledProviders.Contains("deepseek");
        var credits = (snapshot?.Modules ?? []).Where(m => m.Enabled && m.ReportsAccountCredits == true).ToArray();
        var choices = providers.Select(p => p.Provider).Concat(deepSeek ? new[] { "deepseek" } : Array.Empty<string>())
            .Concat(credits.Select(m => m.Provider)).Concat((recorded?.Allowances ?? []).Select(a => a.Provider)).Distinct().ToArray();
        SelectedProvider = requested != null && choices.Contains(requested) ? requested : choices.FirstOrDefault();
        var dashboard = providers.FirstOrDefault(p => p.Provider == SelectedProvider);
        var week = snapshot?.Wallet?.Solo?.Week;
        var header = JsonSerializer.Serialize(new { choices, SelectedProvider, names = choices.Select(NameOf), hasCycle = dashboard != null });
        if (header != headerKey)
        {
            headerKey = header;
            Header(choices, dashboard != null);
        }
        // Updating a balance or completing the records read must not fold the reset list.
        var account = JsonSerializer.Serialize(new { provider = dashboard?.Provider, title = dashboard?.History?.Title,
            empty = choices.Length == 0 && snapshot != null, PacerPalette.Accent, PacerPalette.Light });
        if (account != cycleKey)
        {
            cycleKey = account;
            cycle = null;
            ClearPanel(accounts);
            if (dashboard != null) accounts.Children.Add(Cycle(dashboard));
            if (choices.Length == 0 && snapshot != null)
                accounts.Children.Add(HistoryControls.Card(HistoryControls.Note(Host.Ui.Text("provider.none_enabled"))));
        }
        var balances = JsonSerializer.Serialize(new
        {
            SelectedProvider, deepSeek, wallet = week?.AccessibilityLabel, PacerPalette.Accent, PacerPalette.Light,
            credits = credits.Select(m => new { m.Provider, label = m.Week?.AccessibilityLabel })
        });
        if (balances != weeksKey)
        {
            weeksKey = balances;
            ClearPanel(weeks);
            var rows = credits.Select(m => (m.Provider, m.Week)).ToList();
            if (deepSeek) rows.Insert(0, ("deepseek", week));
            foreach (var row in rows.OrderByDescending(m => m.Provider == SelectedProvider))
                weeks.Children.Add(Week(row.Provider, row.Week));
        }
        if (cycle == null) return;
        cycle.Update(dashboard?.History, dashboard?.GroupWeeks);
        cycle.SetInteractionEnabled(!Host.Busy && Host.Client != null);
        if (showResets && SelectedProvider == requested && dashboard?.History?.Account != null)
        {
            cycle.ShowExpiries();
            showResets = false;
        }
    }

    private static void ClearPanel(StackPanel panel)
    {
        foreach (UIElement item in panel.Children) PageAccessibility.Retire(item);
        panel.Children.Clear();
    }

    private string NameOf(string provider) =>
        recorded != null && recorded.Providers.TryGetValue(provider, out var label) ? label : Host.ProviderName(provider);

    private void Header(string[] choices, bool hasCycle)
    {
        var title = HistoryControls.Value(Labels.Text("quota"), 22);
        AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level1);
        var heading = new StackPanel { Orientation = Orientation.Horizontal };
        heading.Children.Add(title);
        if (hasCycle)
        {
            var subtitle = HistoryControls.Note(Labels.Text("cycle"));
            subtitle.Margin = new Thickness(10, 0, 0, 0);
            heading.Children.Add(subtitle);
        }
        var chips = new WrapPanel { HorizontalAlignment = HorizontalAlignment.Right };
        var kit = new HistoryControls(Format);
        foreach (string provider in choices)
        {
            var chip = kit.Chip(NameOf(provider), provider, provider == SelectedProvider, () => Select(provider));
            chip.Margin = new Thickness(6, 2, 0, 2);
            AutomationProperties.SetAutomationId(chip, "settings.quota.provider." + provider);
            chips.Children.Add(chip);
        }
        SetHeader(HistoryControls.Row(8, 1, heading, chips));
    }

    private Border Cycle(DashboardProvider dashboard)
    {
        string provider = dashboard.Provider;
        var title = HistoryControls.Text(dashboard.History?.Title ?? Host.ProviderName(provider), 13.5, weight: FontWeights.SemiBold);
        AutomationProperties.SetAutomationId(title, "settings.quota.title");
        cycle = new QuotaHistoryView(Host.Ui, PacerPalette.Provider(provider), () => Host.Send("retryQuota", new { provider }), 0);
        var card = HistoryControls.Card(title, cycle);
        AutomationProperties.SetAutomationId(card, "settings.quota." + provider);
        AutomationProperties.SetName(card, title.Text);
        card.Margin = new Thickness(0, 0, 0, 22);
        return card;
    }

    private Border Week(string provider, DeepSeekWeekPresentation? week)
    {
        string title = Host.ProviderName(provider) + " · " + Host.Ui.Text("panel.block.deepseekWeek");
        var content = new StackPanel();
        content.Children.Add(new TextBlock { Text = title, FontSize = 13.5, FontWeight = FontWeights.SemiBold,
            Foreground = PacerPalette.Primary, Margin = new Thickness(0, 0, 0, 12) });
        if (week is { Days.Count: >= 2 }) content.Children.Add(new DeepSeekWeekView(week));
        else
        {
            string key = provider == "deepseek" ? "spendEmpty" : "creditsEmpty";
            content.Children.Add(new TextBlock { Text = Labels.Text(Host.Ui.Has("windows.history." + key) ? key : "empty"),
                FontSize = 12, Foreground = PacerPalette.Secondary });
        }
        var card = SettingsWindow.IslandCard(content, new Thickness(18, 16, 18, 16));
        AutomationProperties.SetAutomationId(card, "settings.quota." + provider);
        AutomationProperties.SetName(card, title);
        return card;
    }
}
