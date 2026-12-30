using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Automation.Provider;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Threading;
using CodexPacer.Windows;
using static HistoryOverviewChecks;

internal static class HistoryRecordsChecks
{
    private static readonly HistoryRecordsReply Choices = new(365, [30, 90, 180, 365, 730]);
    private static readonly HistoryImportProvider[] Services =
        [new("codex", "Codex"), new("claude", "Claude Code"), new("deepseek", "DeepSeek"), new("new-service", "Orbit")];
    private static readonly HistoryImport Idle = new("idle", 8200000000, "8.2 GB", Services[..2], false);
    private static readonly HistoryImport Running = new("running", 3100000000, "3.1 GB", [], true, 8200000000, "8.2 GB");
    private static readonly HistoryImport Stopped = new("stopped", 5100000000, "5.1 GB", [], true);
    private static readonly HistoryImport Done = new("done", 8200000000, "8.2 GB", [], true,
        First: 1800000000000, Last: 1800100000000);

    internal static IEnumerable<(string Id, FrameworkElement View)> Gallery(HistorySamples data)
    {
        foreach (var (id, value) in new (string, HistoryImport?)[]
        {
            ("none", null), ("idle", Idle), ("idle-three", Idle with { Providers = Services[..3] }),
            ("running", Running), ("stopped", Stopped), ("done", Done), ("skipped", Done with { Failures = 3 }),
            ("empty", Done with { First = null, Last = null }), ("failed", Stopped), ("busy", Idle),
            ("confirmation", Idle), ("loading", null), ("read-failure", null)
        })
        {
            using var host = new Host(data, new HistoryClient((method, _, _) => Task.FromResult<object>(method switch
            {
                "historyRecords" when id == "read-failure" => throw new HistoryException("historyReadFailed"),
                "historyRecords" => Choices,
                "historyEstimate" => new HistoryEstimateReply(value),
                _ => new HistoryEmpty()
            }))) { Busy = id == "busy" };
            var page = new HistoryRecordsCard(host);
            if (id == "loading") page.WaitForFormats();
            else page.Open();
            if (id == "failed") host.Client.PublishImport(Stopped with { State = "failed" });
            if (id == "confirmation")
            {
                var dialog = page.Confirmation(_ => { }, out _);
                var sample = new Grid();
                sample.Children.Add(page);
                sample.Children.Add(new Border { Background = System.Windows.Media.Brushes.Black, Opacity = .3 });
                dialog.HorizontalAlignment = HorizontalAlignment.Center;
                dialog.VerticalAlignment = VerticalAlignment.Center;
                dialog.SetResourceReference(Border.BackgroundProperty, "SettingsCard");
                sample.Children.Add(dialog);
                yield return ("records-" + id, sample);
            }
            else yield return ("records-" + id, page);
            page.Leave();
        }
    }

    internal static async Task Run()
    {
        foreach (string language in new[] { "en", "zh-Hans" })
        {
            var data = new HistorySamples(language);
            await Actions(data);
            await LateEstimate(data);
        }
    }

    private static async Task Actions(HistorySamples data)
    {
        var labels = data.Format.Labels;
        bool zh = labels.Catalog.Language == "zh-Hans";
        var retention = Choices;
        HistoryImport? estimate = null;
        int reads = 0, sizes = 0, clears = 0, leaves = 0;
        var actions = new List<string>();
        bool fail = false;
        var pending = new TaskCompletionSource<object>(TaskCreationOptions.RunContinuationsAsynchronously);
        var client = new HistoryClient((method, body, _) =>
        {
            switch (method)
            {
                case "historyRecords": ++reads; return Task.FromResult<object>(retention);
                case "historyEstimate": ++sizes; return Task.FromResult<object>(new HistoryEstimateReply(estimate));
                case "historyRetention":
                    if (fail) throw new HistoryException("historyWriteFailed");
                    retention = retention with { Retention = body.GetProperty("days").GetInt32() };
                    return pending.Task;
                case "historyImport": actions.Add(body.GetProperty("action").GetString()!); break;
                case "historyClear": ++clears; estimate = Idle; break;
                case "historyLeave": ++leaves; break;
            }
            return Task.FromResult<object>(new HistoryEmpty());
        });
        using var host = new Host(data, client);
        var page = new HistoryRecordsCard(host);
        host.Owner.Content = page;
        host.Owner.Resources.MergedDictionaries.Add(new ResourceDictionary
            { Source = new Uri("/CodexPacer;component/SettingsStyles.xaml", UriKind.Relative) });
        SettingsPalette.Apply(host.Owner.Resources, false, true, main: true);
        WindowRendering.Prepare(host.Owner);
        page.Open();
        host.Owner.Show();
        await page.Work;
        await Dispatcher.Yield(DispatcherPriority.ContextIdle);
        var action = Find<Button>(page, "records.import");
        var clear = Find<Button>(page, "records.clear");
        var detail = Find<TextBlock>(page, "records.detail");
        var keep = Find<ComboBox>(page, "records.keep");
        var bar = Find<ProgressBar>(page, "records.progress");
        var error = Find<TextBlock>(page, "records.error");
        Check(!action.IsVisible && !bar.IsVisible && reads == 1 && sizes == 1, "nothing to import");
        var issue = Find<TextBlock>(page, "records.issue");
        Check(!issue.IsVisible, "recording works");
        foreach (string key in new[] { "unsaved", "newer", "damaged" })
        {
            retention = Choices with { Issue = key };
            page.Refresh(); await page.Work;
            Check(issue.IsVisible && issue.Text == labels.Text(key) && labels.Catalog.Has("history." + key), "recording issue " + key);
        }
        retention = Choices;
        page.Refresh(); await page.Work;
        Check(!issue.IsVisible && issue.Text.Length == 0, "recording recovered");
        keep.IsDropDownOpen = true;
        page.Refresh();
        await page.Work;
        Check(keep.IsDropDownOpen, "refresh preserves an open retention menu");
        keep.IsDropDownOpen = false;
        Check(keep.Items.Cast<string>().SequenceEqual(new[] { labels.Text("days", "30"), labels.Text("days", "90"),
            labels.Text("days", "180"), labels.Text("year"), labels.Text("twoYears") }) && keep.SelectedIndex == 3,
            "retention order, years and current choice");
        Check(Find<TextBlock>(page, "records.privacy").Text == labels.Text("privacy") &&
            labels.Text("importTitle") == (zh ? "导入本机以前的记录" : "Import earlier records from this PC"), "localized privacy and title");
        estimate = Idle;
        page.Refresh(); await page.Work;
        Check(action.IsVisible && AutomationProperties.GetName(action) == labels.Text("importStart") &&
            detail.Text == labels.Text("importIdle", zh ? "Codex 和 Claude Code" : "Codex and Claude Code", "8.2 GB"), "idle import");
        client.PublishImport(Idle with { Providers = Services[..3] });
        Check(detail.Text.Contains(zh ? "Codex、Claude Code 和 DeepSeek" : "Codex, Claude Code and DeepSeek", StringComparison.Ordinal),
            "three localized service names");
        client.PublishImport(Idle with { Providers = Services });
        Check(detail.Text.Contains("Orbit", StringComparison.Ordinal), "additional services remain in the list");
        var peer = UIElementAutomationPeer.CreatePeerForElement(action)!;
        ((IInvokeProvider)peer.GetPattern(PatternInterface.Invoke)!).Invoke();
        await PresentationWait.UntilAsync(() => actions.Count == 1, "Import runs from automation");
        client.PublishImport(Running);
        Check(actions[0] == "start" && (string)action.Content == labels.Text("importStop") && bar.IsVisible &&
            Math.Abs(bar.Value - 31.0 / 82) < .001 && detail.Text == labels.Text("importReading", "3.1 GB", "8.2 GB") &&
            AutomationProperties.GetItemStatus(bar) == detail.Text, "progress, size and stop");
        client.PublishImport(Running with { Total = 0 });
        Check(bar.Value == 1, "zero total");
        client.PublishImport(Running with { Bytes = 9000000000 });
        Check(bar.Value == 1, "progress caps at one");
        estimate = Stopped;
        Click(action);
        int before = sizes;
        client.PublishImport(Stopped);
        Check(actions[^1] == "stop" && sizes > before && detail.Text == labels.Text("importStopped", "5.1 GB") &&
            (string)action.Content == labels.Text("importResume") && !bar.IsVisible, "stop estimates remaining bytes and offers Continue");
        estimate = Stopped with { Failures = 1 };
        client.PublishImport(estimate);
        await page.Work;
        Check(action.IsVisible && (string)action.Content == labels.Text("importResume") &&
            detail.Text == labels.Text("importStopped", "5.1 GB") + labels.Text("importMissOne", "1"), "unreadable log can be retried");
        Click(action);
        Check(actions.SequenceEqual(["start", "stop", "start"]), "Continue starts only on request");
        client.PublishImport(Running);
        int beforeDone = reads;
        client.PublishImport(Done with { Failures = 3 });
        await page.Work;
        string dates = labels.Text("importDone", data.Format.Label(Done.First!.Value, "MMMd"), data.Format.Label(Done.Last!.Value, "MMMd"));
        Check(reads > beforeDone && !bar.IsVisible && !action.IsVisible && detail.Text == dates + labels.Text("importMiss", "3"),
            "finished range and skipped files reload records");
        client.PublishImport(Done with { First = null, Last = null, Failures = 1 });
        Check(detail.Text == labels.Text("importEmpty") + labels.Text("importMissOne", "1"), "empty result with one skipped file");
        before = sizes;
        client.PublishImport(Stopped with { State = "failed" });
        Check(error.Text == labels.Text("writeFailed") && sizes > before && action.IsVisible, "failure asks for a new estimate");
        keep.SelectedIndex = 1;
        Check(!clear.IsEnabled && !action.IsEnabled && !keep.IsEnabled && retention.Retention == 90, "retention locks the card while writing");
        pending.SetResult(retention);
        await PresentationWait.UntilAsync(() => clear.IsEnabled, "retention completed");
        Check(keep.SelectedIndex == 1 && error.Text.Length == 0 && keep == Find<ComboBox>(page, "records.keep"),
            "retention reply applies without replacing the picker");
        fail = true;
        keep.SelectedIndex = 2;
        Check(keep.SelectedIndex == 1 && error.Text == labels.Text("writeFailed"), "failed change restores the saved choice");
        host.Busy = true; page.SnapshotChanged(null);
        Check(!action.IsEnabled && !clear.IsEnabled && !keep.IsEnabled, "host busy disables the card");
        host.Busy = false; page.SnapshotChanged(null);
        await Confirm(host, clear, false);
        Check(clears == 0, "Escape cancels Clear");
        await Confirm(host, clear, true);
        await page.Work;
        Check(clears == 1 && keep.SelectedIndex == 1 && (string)action.Content == labels.Text("importStart"),
            "confirmed Clear keeps retention and offers import again");
        page.Leave(); await page.Leaving;
        before = sizes;
        client.PublishImport(Stopped);
        Check(leaves == 1 && sizes == before, "leaving releases records and stops listening");
    }

    private static async Task Confirm(Host host, Button clear, bool accept)
    {
        bool focused = false, closed = false;
        var answer = host.Owner.Dispatcher.InvokeAsync(() =>
        {
            var dialog = host.Owner.OwnedWindows.Cast<Window>().Single();
            try
            {
                var cancel = Find<Button>(dialog, "records.cancel");
                focused = cancel.IsCancel && FocusManager.GetFocusedElement(dialog) == cancel;
                if (accept) Click(Find<Button>(dialog, "records.remove"));
                else PresentationInput.KeyDown(cancel, Key.Escape);
                closed = !dialog.IsVisible;
            }
            finally { if (dialog.IsVisible) dialog.Close(); }
        }, DispatcherPriority.ContextIdle);
        Click(clear);
        await answer;
        Check(focused && closed, "Clear confirmation focuses Cancel and supports keyboard dismissal");
    }

    private static async Task LateEstimate(HistorySamples data)
    {
        var pending = new TaskCompletionSource<object>(TaskCreationOptions.RunContinuationsAsynchronously);
        var client = new HistoryClient((method, _, _) => method == "historyEstimate" ? pending.Task :
            Task.FromResult<object>(method == "historyRecords" ? Choices : new HistoryEmpty()));
        using var host = new Host(data, client);
        var page = new HistoryRecordsCard(host);
        page.Open();
        await page.Work;
        await Task.Run(() => client.PublishImport(Running));
        pending.SetResult(new HistoryEstimateReply(Idle));
        await Dispatcher.Yield(DispatcherPriority.ContextIdle);
        Check((string)Find<Button>(page, "records.import").Content == data.Format.Labels.Text("importStop"),
            "a delayed estimate cannot replace background progress");
        page.Leave();
    }
}
