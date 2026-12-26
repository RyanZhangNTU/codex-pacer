using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using static CodexPacer.Windows.HistoryControls;
using static CodexPacer.Windows.HistoryPageParts;

namespace CodexPacer.Windows;

internal sealed partial class HistoryQuotaPage : HistoryPage
{
    private const string Prefix = "settings.history.quota.";
    private string? requested;
    private bool showResets;
    private HistoryServiceChips services = null!;
    private HistoryControls kit = null!;
    private QuotaHistoryView? cycle;
    private HistoryMeter? cycleMeter;
    private readonly Dictionary<string, string> selectedGroups = [];
    private Border picker = null!;
    private HistoryQuotaGroup[] options = [];
    private SolidColorBrush? cycleInk;
    private Border account = null!, reports = null!;
    private StackPanel balances = null!;
    private HistoryQuotaReply? recorded;
    internal string? SelectedProvider { get; private set; }

    internal HistoryQuotaPage(IHistoryHost host, string? provider, bool showResets) : base(host, HistorySlot.Quota)
    {
        requested = provider;
        this.showResets = showResets;
    }

    internal void Select(string provider, bool resets = false)
    {
        requested = provider;
        showResets = resets;
        if (!IsOpen) return;
        if (!resets) cycle?.SetHistoryExpiries(false);
        SnapshotChanged(Host.Snapshot);
    }

    protected override void OnOpen()
    {
        kit = new(Format);
        services = new(kit, Prefix, p => { if (p != null) Select(p); }, alignRight: true);
        SetHeader(Row(12, 1, Heading(Labels.Text("quota"), Prefix + "title"), services));
        ResetBody();
    }

    protected override void OnLeave() => services.CloseMenu();

    protected override void OnSourcesChanged()
    {
        services.CloseMenu();
        recorded = null;
        ResetBody();
    }

    private void ResetBody()
    {
        cycle = null;
        cycleMeter = null;
        picker = new() { HorizontalAlignment = HorizontalAlignment.Left, Margin = new(0, 0, 0, 22) };
        account = new();
        balances = new();
        reports = new();
        balanceViews.Clear();
        report = null;
        Body.Children.Add(picker);
        Body.Children.Add(account);
        Body.Children.Add(balances);
        Body.Children.Add(reports);
        SnapshotChanged(Host.Snapshot);
    }

    protected override Task Load() => Read((client, token) => client.QuotaAsync(token), reply =>
    {
        recorded = reply;
        SnapshotChanged(Host.Snapshot);
    }, quiet: Host.Client == null && Host.Snapshot != null);

    private string NameOf(string id) => recorded?.Providers.GetValueOrDefault(id)
        ?? Host.Snapshot?.Modules?.FirstOrDefault(m => m.Provider == id)?.DisplayName ?? Host.ProviderName(id);

    internal override void SnapshotChanged(EngineSnapshot? snapshot)
    {
        if (!IsOpen) return;
        var modules = snapshot?.Modules ?? [];
        var enabled = Host.EnabledProviders.ToHashSet();
        var dashboard = snapshot?.QuotaDashboard?.Providers ?? [];
        var wallets = modules.Where(m => m.Enabled && m.Balance == "wallet").Select(m => m.Provider).ToHashSet();
        if (enabled.Contains("deepseek")) wallets.Add("deepseek");
        var credits = modules.Where(m => m.Enabled && (m.ReportsAccountCredits == true || m.Balance == "accountCredits"))
            .Select(m => m.Provider).Concat((snapshot?.AccountCredits ?? []).Where(c => enabled.Contains(c.Provider)).Select(c => c.Provider)).ToHashSet();
        var windows = modules.Where(m => m.Enabled && (m.Balance == "quotaWindows" || m.QuotaGroups != null)).Select(m => m.Provider)
            .Concat(dashboard.Where(d => enabled.Contains(d.Provider)).Select(d => d.Provider))
            .Except(wallets).Except(credits).ToHashSet();
        var providers = windows.Concat(wallets).Concat(credits).Concat((recorded?.Allowances ?? []).Select(a => a.Provider)).ToHashSet();
        var choices = Host.ProviderOrder.Where(providers.Contains).Concat(providers).Distinct().ToArray();
        SelectedProvider = requested != null && providers.Contains(requested) ? requested : choices.FirstOrDefault();
        services.Update(choices, SelectedProvider, NameOf, false);
        var selection = SelectedProvider;
        bool balance = selection != null && (wallets.Contains(selection) || credits.Contains(selection));
        var current = dashboard.FirstOrDefault(p => p.Provider == selection);
        var island = modules.FirstOrDefault(m => m.Provider == selection)?.QuotaGroups;
        var meter = UpdatePicker(balance ? null : selection, island);
        UpdateAccount(meter, current, snapshot, selection != null && windows.Contains(selection));
        UpdateBalances(snapshot, wallets, credits);
        UpdateReport(meter);
    }

    private HistoryMeter? UpdatePicker(string? provider, EngineQuotaGroups? island)
    {
        var groups = provider == null ? [] : recorded?.QuotaGroups.GetValueOrDefault(provider)
            ?? island?.Options.Select(o => new HistoryQuotaGroup(o.Id, o.Label)).ToArray() ?? [];
        if (provider == null || groups.Length == 0)
        {
            picker.Visibility = Visibility.Collapsed;
            picker.Child = null;
            return provider == null ? null : new HistoryMeter(provider);
        }
        string? Valid(string? id) => groups.FirstOrDefault(g => g.Id == id)?.Id;
        string? selected = Valid(island?.Selected);
        string? first = recorded?.Allowances.FirstOrDefault(a => a.Provider == provider)?.Group;
        string group = Valid(selectedGroups.GetValueOrDefault(provider)) ?? selected ?? Valid(first) ?? groups[0].Id;
        // The snapshot can arrive before the first history reply.
        if (recorded != null || selected != null) selectedGroups[provider] = group;
        string name = NameOf(provider);
        picker.Visibility = Visibility.Visible;
        if (picker.Child == null || !Equals(picker.Tag, (provider, name, group)) || !options.SequenceEqual(groups))
        {
            options = groups;
            picker.Tag = (provider, name, group);
            var track = Segmented(name, groups.Select(g => (g.Id, g.Name)).ToArray(), group, id =>
            {
                picker.Tag = (provider, name, id);
                selectedGroups[provider] = id;
                SnapshotChanged(Host.Snapshot);
            });
            var row = (StackPanel)track.Child;
            for (int i = 0; i < groups.Length; i++)
                Identify((RadioButton)row.Children[i], Prefix + "group." + groups[i].Id);
            picker.Child = Identify(track, Prefix + "group");
        }
        return new(provider, group);
    }

    private void UpdateAccount(HistoryMeter? meter, DashboardProvider? dashboard, EngineSnapshot? snapshot, bool enabled)
    {
        if (meter is not HistoryMeter current || !enabled)
        {
            cycle = null;
            cycleMeter = null;
            if (meter != null)
            {
                if (account.Child == null || account.Tag as string != "off")
                    account.Child = Identify(Card(Text(Labels.Text("quotaOff"))), Prefix + "off");
                account.Tag = "off";
            }
            else
            {
                account.Child = null;
                account.Tag = null;
            }
            return;
        }
        string provider = current.Provider;
        int place = recorded?.QuotaGroups.ContainsKey(provider) == true ? recorded.GroupPlace(current) :
            current.Group == null ? 0 : Array.FindIndex(options, g => g.Id == current.Group);
        var color = new HistoryPalette(this).Quota(provider, place).Color;
        if (cycle == null || cycleMeter != current)
        {
            cycleMeter = current;
            cycleInk = new(color);
            cycle = new QuotaHistoryView(Host.Ui, cycleInk, () => Host.Send("retryQuota", new { provider }), 0);
            account.Tag = null;
            account.Child = cycle.HistorySection(Labels.Text("remaining"), Prefix + "account");
        }
        else if (cycleInk != null && cycleInk.Color != color) cycleInk.Color = color;
        cycle.UpdateAccount(dashboard, snapshot, current.Group);
        cycle.SetInteractionEnabled(!Host.Busy && snapshot != null);
        if (showResets && provider == requested && dashboard?.History?.Account != null)
        {
            cycle.SetHistoryExpiries(true);
            showResets = false;
        }
    }
}

// Opt in to the History section layout. The provider panes keep their inline row.
internal sealed partial class QuotaHistoryView
{
    private TextBlock projection = null!;
    private Border warningHelp = null!;

    internal FrameworkElement HistorySection(string title, string id)
    {
        var heading = (Grid)Children[0];
        Children.Remove(heading);
        heading.Margin = new(0);
        var label = HistoryControls.Text(title, 12, true, FontWeights.SemiBold);
        AutomationProperties.SetHeadingLevel(label, AutomationHeadingLevel.Level2);
        var header = HistoryControls.Row(6, 1, label, heading);
        header.Margin = new(4, 0, 4, 0);
        source.TextTrimming = TextTrimming.CharacterEllipsis;
        projection = HistoryControls.Text("", 12, true);
        projection.Margin = new(0, 4, 0, 8);
        Children.Insert(Children.IndexOf(placeholder) + 1, projection);
        warningHelp = SettingsWindow.InfoBox("");
        var info = SettingsWindow.InfoButton(ui, ui.Text("quota.chart_warning"), warningHelp, id + ".warning");
        warning.Children.Add(info);
        Children.Remove(warning);
        int index = Children.IndexOf(details) - 1;
        Children.Insert(index, warning);
        Children.Insert(index + 1, warningHelp);
        var credits = accountRow.Children[1];
        credits.ClearValue(ToolTipProperty);
        AutomationProperties.SetHelpText(credits, ui.Text("account.credits_help"));
        resets.Click += (_, _) => ExpiryHelp();
        AutomationProperties.SetAutomationId(heading, id + ".status");
        AutomationProperties.SetAutomationId(projection, id + ".projection");
        AutomationProperties.SetAutomationId(refresh, id + ".refresh");
        AutomationProperties.SetAutomationId(details, id + ".details");
        AutomationProperties.SetAutomationId(account, id + ".credits");
        AutomationProperties.SetAutomationId(accountDetails, id + ".expiries");
        AutomationProperties.SetAutomationId(buckets, id + ".windows");
        var section = HistoryControls.Stack(8, header, HistoryControls.Card(this));
        AutomationProperties.SetAutomationId(section, id);
        return section;
    }

    private void ExpiryHelp()
    {
        string action = ui.Text(showExpiries ? "account.hide_expiries" : "account.show_expiries");
        AutomationProperties.SetHelpText(resets, data?.Account?.ExpiryDescription is { Length: > 0 } description
            ? action + " " + description : action);
    }

    internal void SetHistoryExpiries(bool expanded)
    {
        showExpiries = expanded;
        UpdateDisclosure();
        ExpiryHelp();
    }

    internal void UpdateAccount(DashboardProvider? provider, EngineSnapshot? snapshot, string? group)
    {
        var next = provider?.History;
        if (next?.Account is { } current && data?.Account is { } previous &&
            (current with { Expiries = previous.Expiries }) == previous && current.Expiries.SequenceEqual(previous.Expiries))
            next = next with { Account = previous };
        if (group != null && next != null)
        {
            var curve = provider?.GroupWeeks?.FirstOrDefault(w => w.Id == group)?.Chart;
            next = next with
            {
                Chart = curve, Placeholder = curve == null ? next.Placeholder : null,
                Buckets = next.Buckets.Where(b => b.Id == group).Select(b => b with { Title = null }).ToArray()
            };
        }
        Update(next);
        chart?.UseLeadingAxis();
        var weekly = provider?.Weekly;
        SetText(projection, group == null ? weekly?.ProjectionText : null);
        projection.SetResourceReference(TextBlock.ForegroundProperty, weekly?.ProjectionWarns == true ? "SettingsWarning" : "SettingsSecondary");
        warning.ToolTip = resets.ToolTip = null;
        ExpiryHelp();
        ((TextBlock)warningHelp.Child).Text = next?.Warning ?? "";
        if (next?.Warning == null) warningHelp.Visibility = Visibility.Collapsed;
        if (next == null) return;
        var windows = snapshot?.GroupedQuota?.FirstOrDefault(q => q.Provider == provider?.Provider)?.Buckets.SelectMany(b => b.Windows)
            ?? snapshot?.Quota.FirstOrDefault(q => q.Provider == provider?.Provider)?.Windows ?? [];
        var timings = windows.ToLookup(w => w.Id);
        foreach (var pair in buckets.Children.OfType<StackPanel>().Zip(next.Buckets))
        foreach (var line in pair.First.Children.OfType<QuotaReadingHost>().Zip(pair.Second.Windows))
        {
            var window = line.Second;
            var reading = line.First;
            var track = (LegacyQuotaTrack)reading.Children[1];
            var footer = (Grid)reading.Children[2];
            track.ToolTip = null;
            ((TextBlock)footer.Children[0]).ToolTip = null;
            footer.Visibility = timings.Contains(window.Id) && !timings[window.Id].Any(w => w.ResetsAt != null)
                ? Visibility.Collapsed : Visibility.Visible;
            AutomationProperties.SetHelpText(reading, window.ResetDate + " " + ui.Text("quota.track_help"));
        }
    }
}
