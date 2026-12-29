using System;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using static CodexPacer.Windows.HistoryControls;

namespace CodexPacer.Windows;

internal sealed partial class HistoryRecordsCard : HistoryPage
{
    internal const string Anchor = "settings.history.records";
    private readonly ComboBox keep = new() { MaxWidth = 240 };
    private readonly Button import = new(), clear = new();
    private readonly ProgressBar progress = new() { Maximum = 1, Height = 4, Margin = new(14, 5, 14, 10) };
    private readonly TextBlock detail = Note(""), error = Note(""), issue = Note("");
    private readonly StackPanel card = new(), importRow = new();
    private HistoryClient? observer;
    private Action<HistoryImport>? handler;
    private HistoryRecordsReply? records;
    private HistoryImport? current, duringWrite;
    private int source, estimate;
    private bool selecting, writing, keepResult, scrollPending;
    private Window? confirmation;

    internal HistoryRecordsCard(IHistoryHost host) : base(host, HistorySlot.Records)
    {
        AutomationProperties.SetAutomationId(this, Anchor);
        AutomationProperties.SetName(this, host.Ui.Text("history.record"));
        RequestBringIntoView += (_, e) =>
        {
            if (e.TargetObject == this && records == null) scrollPending = true;
        };
    }

    protected override void OnOpen()
    {
        var title = Text(Labels.Text("record"), 12, true, FontWeights.SemiBold);
        AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level2);
        title.Margin = new(4, 0, 4, 8);
        Identify(title, "title", title.Text);
        Identify(keep, "keep", Labels.Text("keep"));
        issue.TextWrapping = TextWrapping.Wrap;
        AutomationProperties.SetAutomationId(issue, Anchor + ".issue");
        keep.SelectionChanged += async (_, _) =>
        {
            if (selecting || records == null || !CanWrite || keep.SelectedIndex < 0) return;
            int days = records.RetentionChoices[keep.SelectedIndex];
            if (days != records.Retention) await Write(days);
        };
        Identify(clear, "clear", Labels.Text("clear"));
        clear.Content = Labels.Text("clear");
        clear.SetResourceReference(Control.ForegroundProperty, "SettingsErrorText");
        clear.Click += async (_, _) =>
        {
            if (!CanWrite || confirmation != null) return;
            int ticket = source;
            confirmation = Dialog();
            bool confirmed = confirmation.ShowDialog() == true;
            confirmation = null;
            if (confirmed && ticket == source && CanWrite) await Write(null);
        };

        Identify(import, "import", Labels.Text("importStart"));
        import.Click += async (_, _) =>
        {
            if (!CanWrite || current?.State is not ("running" or "idle" or "stopped")) return;
            await Write(null, current.State != "running");
        };
        detail.TextWrapping = TextWrapping.Wrap;
        AutomationProperties.SetAutomationId(detail, Anchor + ".detail");
        progress.SetResourceReference(StyleProperty, "SettingsProgressBar");
        Identify(progress, "progress", Labels.Text("importTitle"));
        importRow.Children.Add(SettingsWindow.InfoRow(Host.Ui, Labels.Text("importTitle"), import, detail: detail));
        importRow.Children.Add(progress);
        importRow.Children.Add(RowDivider(14));
        importRow.Visibility = Visibility.Collapsed;

        var footer = Note(Labels.Text("privacy"));
        footer.TextWrapping = TextWrapping.Wrap;
        footer.Margin = new(4, 8, 4, 0);
        Identify(footer, "privacy", footer.Text);
        card.Children.Add(title);
        card.Children.Add(Surface(Stack(0, importRow, SettingsWindow.InfoRow(Host.Ui, Labels.Text("keep"), keep, detail: issue),
            RowDivider(14), SettingsWindow.InfoRow(Host.Ui, Labels.Text("remove"), clear))));
        card.Children.Add(footer);
        card.Visibility = Visibility.Collapsed;
        error.TextWrapping = TextWrapping.Wrap;
        AutomationProperties.SetLiveSetting(error, AutomationLiveSetting.Polite);
        var retry = new Button { Content = Host.Ui.Text("connections.retry"), VerticalAlignment = VerticalAlignment.Center };
        Identify(error, "error", "");
        Identify(retry, "retry", Host.Ui.Text("connections.retry"));
        retry.Click += (_, _) => Refresh();
        var failure = Row(10, 0, error, retry);
        failure.Margin = new(4, 8, 4, 12);
        failure.Visibility = Visibility.Collapsed;
        Children.Add(failure);
        Children.Add(card);
    }

    private static void Identify(DependencyObject element, string part, string name)
    {
        AutomationProperties.SetAutomationId(element, Anchor + "." + part);
        AutomationProperties.SetName(element, name);
    }

    private void Failure(string? key)
    {
        error.Text = key == null ? "" : Labels.Text(key);
        AutomationProperties.SetName(error, error.Text);
        ((Grid)error.Parent).Visibility = key == null ? Visibility.Collapsed : Visibility.Visible;
    }

    protected override Task Load()
    {
        if (writing || confirmation != null) return Task.CompletedTask;
        Visibility = Visibility.Visible;
        Failure(null);
        int revision = ++estimate;
        bool size = !keepResult;
        return Read<HistoryRecordsReply?>(async (client, token) =>
        {
            try { return await client.RecordsAsync(token); }
            catch (HistoryException e) when (e.Error == HistoryError.Unavailable) { return null; }
        }, reply =>
        {
            if (reply == null)
            {
                Disconnect();
                Visibility = Visibility.Collapsed;
                return;
            }
            Apply(reply);
            if (scrollPending)
            {
                scrollPending = false;
                _ = Dispatcher.InvokeAsync(() => { if (IsOpen && IsVisible) BringIntoView(); },
                    System.Windows.Threading.DispatcherPriority.Loaded);
            }
            if (observer == null && Host.Client is { } client)
            {
                observer = client;
                int ticket = source;
                handler = value =>
                {
                    if (Dispatcher.CheckAccess()) Receive(ticket, value);
                    else _ = Dispatcher.InvokeAsync(() => Receive(ticket, value));
                };
                observer.ImportChanged += handler;
            }
            if (size && revision == estimate) _ = Estimate();
        });
    }

    private void Apply(HistoryRecordsReply reply)
    {
        selecting = true;
        try
        {
            if (records == null || !records.RetentionChoices.SequenceEqual(reply.RetentionChoices))
                keep.ItemsSource = reply.RetentionChoices.Select(days => days switch
                {
                    365 => Labels.Text("year"), 730 => Labels.Text("twoYears"), _ => Labels.Text("days", Format.Count(days))
                }).ToArray();
            records = reply;
            issue.Text = reply.Issue is "unsaved" or "newer" or "damaged" ? Labels.Text(reply.Issue) : "";
            issue.Visibility = issue.Text.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
            keep.SelectedIndex = Array.IndexOf(reply.RetentionChoices, reply.Retention);
            card.Visibility = Visibility.Visible;
            card.IsEnabled = CanWrite;
        }
        finally { selecting = false; }
    }

    private bool CanWrite => IsOpen && records != null && !Host.Busy && !writing;
    internal override void SnapshotChanged(EngineSnapshot? snapshot) => card.IsEnabled = CanWrite;

    private async Task Estimate()
    {
        int ticket = ++estimate;
        bool ok = await Lookup(async (client, token) =>
        {
            try { return await client.EstimateAsync(token); }
            catch (HistoryException e) when (e.Error == HistoryError.Unavailable) { return new HistoryEstimateReply(null); }
        }, reply =>
        {
            if (ticket != estimate) return;
            if (reply.Import?.State == "failed")
            {
                Failure("writeFailed");
                ShowImport(null);
            }
            else ShowImport(reply.Import);
        });
        if (!ok && ticket == estimate && error.Text.Length == 0) Failure("readFailed");
    }

    private void Receive(int ticket, HistoryImport value)
    {
        if (!IsOpen || ticket != source) return;
        if (writing)
        {
            duringWrite = value;
            return;
        }
        ++estimate;
        if (value.State == "failed")
        {
            Failure("writeFailed");
            _ = Estimate();
            return;
        }
        ShowImport(value);
        if (value.State is "done" or "stopped")
        {
            keepResult = value.State == "done";
            Refresh();
            keepResult = false;
        }
    }

    private async Task Write(int? days, bool? start = null)
    {
        int ticket = source;
        ++estimate;
        var focus = Keyboard.FocusedElement as UIElement;
        bool restore = card.IsKeyboardFocusWithin;
        writing = true;
        duringWrite = null;
        card.IsEnabled = false;
        Failure(null);
        bool ok = await Lookup<HistoryRecordsReply?>(async (client, token) =>
        {
            if (start.HasValue) await client.ImportAsync(start.Value, token);
            else if (days.HasValue) return await client.RetentionAsync(days.Value, token);
            else await client.ClearAsync(token);
            return null;
        }, reply =>
        {
            if (reply != null) Apply(reply);
            else if (!start.HasValue) ShowImport(null);
        });
        if (!IsOpen || source != ticket) return;
        writing = false;
        card.IsEnabled = CanWrite;
        if (!ok)
        {
            if (records != null) Apply(records);
            Failure("writeFailed");
            _ = Estimate();
        }
        else if (!start.HasValue) Refresh();
        else if (duringWrite != null) Receive(ticket, duringWrite);
        else if (start == false) _ = Estimate();
        duringWrite = null;
        if (restore && Host.Owner.IsActive && focus is { IsVisible: true, IsEnabled: true } &&
            (Keyboard.FocusedElement == null || card.IsKeyboardFocusWithin)) focus.Focus();
    }

    private void ShowImport(HistoryImport? value)
    {
        current = value;
        importRow.Visibility = value == null ? Visibility.Collapsed : Visibility.Visible;
        if (value == null) return;
        string? action = value.State switch
        {
            "idle" => "importStart", "stopped" => "importResume", "running" => "importStop", _ => null
        };
        detail.Text = value.State switch
        {
            "idle" => Labels.Text("importIdle", Labels.ProviderNames(value.Providers), value.BytesText),
            "running" => Labels.Text("importReading", value.BytesText, value.TotalText ?? value.BytesText),
            "stopped" => Labels.Text("importStopped", value.BytesText),
            _ => value.First is long first && value.Last is long last
                ? Labels.Text("importDone", Format.Label(first, "MMMd"), Format.Label(last, "MMMd"))
                : Labels.Text("importEmpty")
        };
        if (value.State is ("done" or "stopped") && value.Failures is > 0)
            detail.Text += Labels.Text(value.Failures == 1 ? "importMissOne" : "importMiss", Format.Count(value.Failures.Value));
        import.Visibility = action == null ? Visibility.Collapsed : Visibility.Visible;
        string caption = action == null ? "" : Labels.Text(action);
        import.Content = caption;
        AutomationProperties.SetName(import, caption);
        AutomationProperties.SetHelpText(import, detail.Text);
        progress.Visibility = value.State == "running" ? Visibility.Visible : Visibility.Collapsed;
        progress.Value = value.Total is > 0 ? Math.Clamp((double)value.Bytes / value.Total.Value, 0, 1) : 1;
        AutomationProperties.SetItemStatus(progress, detail.Text);
        AutomationProperties.SetHelpText(progress, detail.Text);
    }

    internal FrameworkElement Confirmation(Action<bool> finish, out Button cancel)
    {
        var heading = Text(Labels.Text("confirm"), 14, weight: FontWeights.SemiBold);
        heading.TextWrapping = TextWrapping.Wrap;
        AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level1);
        var message = Text(Labels.Text("consequence"), 13);
        message.TextWrapping = TextWrapping.Wrap;
        cancel = new Button { Content = Host.Ui.Text("common.cancel"), IsCancel = true, MinWidth = 72 };
        Identify(cancel, "cancel", Host.Ui.Text("common.cancel"));
        cancel.Click += (_, _) => finish(false);
        var remove = new Button { Content = Labels.Text("remove") };
        Identify(remove, "remove", Labels.Text("remove"));
        remove.SetResourceReference(StyleProperty, "SettingsProminentButton");
        remove.SetResourceReference(Control.BackgroundProperty, "SettingsErrorText");
        remove.SetResourceReference(Control.ForegroundProperty, "SettingsCard");
        remove.Click += (_, _) => finish(true);
        var content = Stack(14, heading, message, Row(8, 0, new Border(), cancel, remove));
        return new Border { Width = 414, Padding = new(24), Child = content };
    }

    private Window Dialog()
    {
        var dialog = new Window
        {
            Owner = Host.Owner, Language = Host.Owner.Language, Title = Labels.Text("remove"),
            WindowStartupLocation = WindowStartupLocation.CenterOwner, ResizeMode = ResizeMode.NoResize,
            SizeToContent = SizeToContent.WidthAndHeight, ShowInTaskbar = false, UseLayoutRounding = true
        };
        WindowRendering.Prepare(dialog);
        Identify(dialog, "confirmation", Labels.Text("confirm"));
        dialog.Resources.MergedDictionaries.Add(Host.Owner.Resources);
        dialog.SetResourceReference(Control.BackgroundProperty, "SettingsCard");
        dialog.Content = Confirmation(result => dialog.DialogResult = result, out var cancel);
        FocusManager.SetFocusedElement(dialog, cancel);
        dialog.Loaded += (_, _) => cancel.Focus();
        dialog.PreviewKeyDown += (_, e) =>
        {
            if (e.Key != Key.Escape) return;
            e.Handled = true;
            dialog.DialogResult = false;
        };
        return dialog;
    }

    private void Disconnect()
    {
        ++source;
        ++estimate;
        if (observer != null) observer.ImportChanged -= handler;
        observer = null;
        handler = null;
        confirmation?.Close();
        records = null;
        duringWrite = null;
        scrollPending = false;
        writing = false;
        card.Visibility = Visibility.Collapsed;
        ShowImport(null);
    }

    protected override void OnSourcesChanged() => Disconnect();
    protected override void OnLeave() => Disconnect();
}
