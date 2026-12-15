using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;

namespace CodexPacer.Windows;

internal sealed partial class SettingsWindow
{
    private readonly Dictionary<string, CheckBox> reminderKinds = new(), reminderFollows = new();
    private StackPanel? reminderQuotaRows, reminderWalletRows, reminderCreditRows, reminderResetRows;
    private Grid? reminderQuotaHeader, reminderWalletHeader, reminderCreditHeader;
    private FrameworkElement[] reminderColumns = [];
    private TextBox? reminderResetDays;
    private readonly System.Collections.Generic.Dictionary<string, TextBlock> reminderCreditTitles = new();
    private readonly Dictionary<string, Border> reminderCreditCards = new();
    private readonly Dictionary<string, (TextBox Low, CheckBox Expiry, TextBox Days)> reminderCreditFields = new();
    private bool reminderRebuildPending;
    private TextBox? reminderLow, reminderSpike;
    private TextBlock? reminderAmountIssue, notificationIssue;
    private CheckBox? popupSwitch, notificationSwitch;
    private CheckBox? alertSoundSwitch;
    private Grid? soundRow;
    private Button? soundPicker;
    private IReadOnlyList<string> soundNames = [];
    private ComboBox? reminderRetention;
    private double? reminderLowValue, reminderSpikeValue;
    private readonly string?[] reminderPendingAmount = [null, null];

    private void ClearReminders()
    {
        reminderKinds.Clear(); reminderFollows.Clear(); reminderQuotaRows = reminderWalletRows = reminderCreditRows = reminderResetRows = null; reminderResetDays = null;
        reminderCreditTitles.Clear(); reminderCreditCards.Clear(); reminderCreditFields.Clear();
        reminderQuotaHeader = reminderWalletHeader = reminderCreditHeader = null; reminderColumns = [];
        reminderLow = reminderSpike = null; reminderAmountIssue = notificationIssue = null; popupSwitch = notificationSwitch = null; reminderRetention = null;
        reminderLowValue = reminderSpikeValue = null; Array.Clear(reminderPendingAmount);
        alertSoundSwitch = null; soundRow = null; soundPicker = null;
    }
    private const double NotifyColumn = 76;

    /// One event: its title (with a note or an amount), then where it reminds
    /// you: the collapsed bar and system notifications, as on the Mac.
    private Grid MatrixRow(string title, UIElement bar, UIElement system, string? note = null, FrameworkElement? field = null)
    {
        var row = new Grid { MinHeight = 44, Margin = new Thickness(14, 0, 14, 0) };
        row.ColumnDefinitions.Add(new ColumnDefinition()); row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(NotifyColumn) }); row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(NotifyColumn) });
        var left = new WrapPanel { VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 8, 8, 8) };
        var label = Label(title); label.Margin = new Thickness(0, 0, 10, 0); left.Children.Add(label);
        if (note != null) { var detail = Detail(note); detail.FontSize = 11.5; detail.Margin = new Thickness(0, 1, 10, 0); detail.VerticalAlignment = VerticalAlignment.Center; left.Children.Add(detail); }
        if (field != null) { field.VerticalAlignment = VerticalAlignment.Center; left.Children.Add(field); }
        row.Children.Add(left);
        foreach (var (cell, column) in new[] { (bar, 1), (system, 2) })
        { if (cell is FrameworkElement element) { element.HorizontalAlignment = HorizontalAlignment.Center; element.VerticalAlignment = VerticalAlignment.Center; } Grid.SetColumn(cell, column); row.Children.Add(cell); }
        return row;
    }
    private TextBlock NoneCell()
    { var text = Label("—", 13); text.SetResourceReference(TextBlock.ForegroundProperty, "SettingsDisabled"); AutomationProperties.SetName(text, ui.Text("main.notify.unavailable")); return text; }
    /// A collapsed-bar warning the user chooses here; Collapsed Bar's warnings
    /// card keeps their style and limit and links back to this page.
    private CheckBox BarCell(string kind, string title)
    {
        var check = new CheckBox { Style = (Style)FindResource("SettingsCheck") };
        Identify(check, "settings.reminders." + kind, title + " · " + ui.Text("main.notify.bar")); editors.Add(check); reminderKinds[kind] = check;
        BindToggle(check, (p, value) => (p.TaskbarMode ? NativeCompactBar.Taskbar : NativeCompactBar.Shared)
            .EditAsync(p, ui.Language, NativeCompactBar.Providers(p, engine?.LatestSnapshot), new(value ? "warning" : "warningOff", kind)));
        return check;
    }
    /// System notifications still follow their one switch (DeepSeek's also its
    /// collapsed-bar warning), so this column only shows the result.
    private CheckBox FollowsCell(string kind, string title)
    {
        // As on the Mac (`.help`), the disabled check names the switch it follows.
        var check = new CheckBox { Style = (Style)FindResource("SettingsCheck"), IsEnabled = false, ToolTip = ui.Text("main.notify.follows") };
        ToolTipService.SetShowOnDisabled(check, true);
        Identify(check, "settings.reminders." + kind + ".system", title + " · " + ui.Text("settings.system_notifications"));
        AutomationProperties.SetHelpText(check, ui.Text("main.notify.follows")); reminderFollows[kind] = check; return check;
    }
    private Grid MatrixHeader(string id, string? title = null)
    {
        var header = new Grid();
        header.ColumnDefinitions.Add(new ColumnDefinition());
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        header.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        header.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        AutomationProperties.SetAutomationId(header, "settings.reminders." + id + ".header");
        if (title != null) header.Children.Add(SectionTitle(title));
        return header;
    }
    private FrameworkElement[] MatrixColumns()
    {
        // Two plain labels over the check columns, as on the Mac.
        var labels = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 0, 15, 8), VerticalAlignment = VerticalAlignment.Bottom };
        Grid.SetColumn(labels, 1);
        AutomationProperties.SetAutomationId(labels, "settings.reminders.columns");
        foreach (string key in new[] { "main.notify.bar", "settings.system_notifications" })
        {
            var label = Label(ui.Text(key), 11.5, FontWeights.Medium);
            label.Width = NotifyColumn; label.TextAlignment = TextAlignment.Center; label.TextTrimming = TextTrimming.CharacterEllipsis;
            label.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary");
            labels.Children.Add(label);
        }
        return [labels];
    }
    private Border TaskEventsCard()
    {
        var popups = Toggle("show_expand.popups", "show_expand.popups_info", "settings.reminders.popups", out var popup);
        popupSwitch = popup; editors.Add(popup);
        BindToggle(popup, (p, on) => p with { IslandAlertPopups = on });
        var sound = Toggle("main.notify.alert_sound", "main.notify.alert_sound_info", "settings.reminders.alertSound", out var alertSound);
        alertSoundSwitch = alertSound; editors.Add(alertSound);
        BindToggle(alertSound, (p, on) => p with { TaskAlertSound = on });
        soundRow = AlertSoundPicker();
        var notifications = Toggle("settings.system_notifications", "settings.system_notifications_detail", "settings.reminders.notifications", out var check);
        notificationSwitch = check;
        RoutedEventHandler toggleNotifications = async (_, _) =>
        {
            if (synchronizing || this.notifications == null) return;
            var result = await this.notifications.SetEnabledAsync(check.IsChecked == true);
            if (sourceClosed) return;
            if (result == NotificationChangeResult.SaveFailed) ShowIssue("windows.settings.save_failed");
            RefreshValues();
        };
        check.Checked += toggleNotifications; check.Unchecked += toggleNotifications; editors.Add(check);
        notificationIssue = Label("", 12); notificationIssue.TextWrapping = TextWrapping.Wrap; notificationIssue.SetResourceReference(TextBlock.ForegroundProperty, "SettingsWarning"); Identify(notificationIssue, "settings.reminders.notifications.issue", "");
        var systemSettings = new Button { Content = ui.Text("common.open_settings") };
        Identify(systemSettings, "settings.reminders.notifications.settings", ui.Text("settings.system_notifications") + ": " + ui.Text("common.open_settings"));
        systemSettings.Click += (_, _) =>
        {
            try { openNotificationSettings(); }
            catch (Exception error) when (error is System.ComponentModel.Win32Exception or InvalidOperationException or System.IO.IOException)
            { ShowIssue("windows.settings.notifications_failed"); }
        };
        // When Windows blocks notifications, the reason and a way to Settings take a row of their own.
        var issueRow = Row(notificationIssue, systemSettings);
        issueRow.SetBinding(VisibilityProperty, new System.Windows.Data.Binding(nameof(Visibility)) { Source = notificationIssue });

        var picker = new ComboBox { SelectedValuePath = "Tag" };
        reminderRetention = picker; Identify(picker, "settings.reminders.retention", ui.Text("reminders.retention")); editors.Add(picker);
        foreach (var (minutes, key) in new[] { (5, "settings.five_minutes"), (15, "settings.fifteen_minutes"), (30, "settings.thirty_minutes"),
            (60, "settings.one_hour"), (240, "settings.four_hours"), (0, "settings.until_clicked") })
            picker.Items.Add(new ComboBoxItem { Tag = minutes, Content = ui.Text(key) });
        picker.SelectionChanged += async (_, _) =>
        {
            if (!synchronizing && picker.IsEnabled && picker.SelectedValue is int minutes) await Change(p => p with { RetentionMinutes = minutes });
        };
        var card = Card(popups, sound, soundRow, notifications, issueRow, InfoRow(ui.Text("reminders.retention"), picker));
        Identify(card, "settings.reminders.taskEvents", ui.Text("main.notify.group.task_events"));
        return card;
    }
    private void BuildReminders()
    {
        SetSubtitle("main.subtitle.notifications");
        form.Children.Add(SectionTitle(ui.Text("main.notify.group.task_events")));
        form.Children.Add(TaskEventsCard());

        reminderColumns = MatrixColumns();
        reminderQuotaRows = new StackPanel();
        reminderQuotaRows.Children.Add(reminderQuotaHeader = MatrixHeader("quota", ui.Text("main.notify.group.quota")));
        reminderQuotaRows.Children.Add(Card(MatrixRow(ui.Text("warning.fiveHour"), BarCell("fiveHour", ui.Text("warning.fiveHour")), FollowsCell("fiveHour", ui.Text("warning.fiveHour")), ui.Text("main.notify.low_quota_note")),
            MatrixRow(ui.Text("warning.quotaDelay"), BarCell("quotaDelay", ui.Text("warning.quotaDelay")), NoneCell())));
        // Codex's banked resets: the bar warning, the notification that follows it and how many days ahead count.
        reminderResetRows = new StackPanel();
        reminderResetRows.Children.Add(Card(MatrixRow(ui.Text("main.notify.reset_expiry"), BarCell("resetExpiry", ui.Text("main.notify.reset_expiry")),
            FollowsCell("resetExpiry", ui.Text("main.notify.reset_expiry")), ui.Text("main.notify.reset_expiry_note")), ResetLeadRow()));
        reminderQuotaRows.Children.Add(reminderResetRows);
        reminderQuotaRows.Children.Add(SectionTitle(ui.Text("main.pane.remote")));
        reminderQuotaRows.Children.Add(Card(MatrixRow(ui.Text("warning.ssh"), BarCell("ssh", ui.Text("warning.ssh")), NoneCell())));
        form.Children.Add(reminderQuotaRows);

        reminderWalletRows = new StackPanel();
        reminderWalletRows.Children.Add(reminderWalletHeader = MatrixHeader("deepseek", "DeepSeek"));
        var budget = new Button { Content = ui.Text("main.notify.budget_link"), Style = (Style)FindResource("SettingsLink"), FontSize = 12.5 };
        Identify(budget, "settings.reminders.budget_link", ui.Text("main.notify.budget_link")); budget.Click += async (_, _) => await NavigateAsync("deepseek");
        reminderAmountIssue = Detail(""); reminderAmountIssue.Visibility = Visibility.Collapsed; reminderAmountIssue.Margin = new Thickness(14, 0, 14, 10);
        reminderAmountIssue.SetResourceReference(TextBlock.ForegroundProperty, "SettingsWarning"); Identify(reminderAmountIssue, "settings.reminders.amount.issue", "");
        var wallet = new StackPanel();
        wallet.Children.Add(MatrixRow(ui.Text("main.notify.low_balance"), BarCell("lowBalance", ui.Text("main.notify.low_balance")), FollowsCell("lowBalance", ui.Text("main.notify.low_balance")), field: ReminderAmount(true)));
        wallet.Children.Add(Hairline(14));
        wallet.Children.Add(MatrixRow(ui.Text("main.notify.spike"), BarCell("spendSpike", ui.Text("main.notify.spike")), FollowsCell("spendSpike", ui.Text("main.notify.spike")), field: ReminderAmount(false)));
        wallet.Children.Add(Hairline(14));
        wallet.Children.Add(MatrixRow(ui.Text("main.notify.budget"), BarCell("budget", ui.Text("main.notify.budget")), FollowsCell("budget", ui.Text("main.notify.budget")), field: budget));
        wallet.Children.Add(reminderAmountIssue);
        reminderWalletRows.Children.Add(Card(wallet));
        reminderWalletRows.Children.Add(CardFooter(ui.Text("main.notify.deepseek_one")));
        form.Children.Add(reminderWalletRows);

        // Account credits, under each module that reports them, as DeepSeek's balance.
        reminderCreditRows = new StackPanel();
        var creditModules = (engine?.LatestSnapshot?.Modules ?? []).Where(module => module.ReportsAccountCredits == true).ToArray();
        foreach (var module in creditModules)
        {
            var title = SectionTitle(PaneTitle(module.Provider)); reminderCreditRows.Children.Add(title);
            reminderCreditTitles[module.Provider] = title;
            var card = Card(CreditsLowRow(module.Provider), CreditsExpiryRow(module.Provider));
            reminderCreditCards[module.Provider] = card; reminderCreditRows.Children.Add(card);
        }
        if (creditModules.Length > 0)
        {
            reminderCreditRows.Children.Add(reminderCreditHeader = MatrixHeader("lowCredits"));
            reminderCreditRows.Children.Add(Card(MatrixRow(ui.Text("main.notify.low_credits"), BarCell("lowCredits", ui.Text("main.notify.low_credits")),
                FollowsCell("lowCredits", ui.Text("main.notify.low_credits")), ui.Text("main.notify.low_credits_note"))));
        }
        form.Children.Add(reminderCreditRows);
    }

    private Grid AlertSoundPicker()
    {
        string title = ui.Text("main.notify.sound");
        var picker = new Button { MaxWidth = 320, ContentTemplate = (DataTemplate)FindResource("SettingsChoiceText") };
        Identify(picker, "settings.reminders.sound", title); editors.Add(picker); soundPicker = picker;
        var menu = new ContextMenu { PlacementTarget = picker, Placement = System.Windows.Controls.Primitives.PlacementMode.Bottom,
            MaxHeight = 300, Style = (Style)FindResource("SettingsConnectionMenu"), Language = Language };
        menu.Resources.MergedDictionaries.Add(Resources);
        picker.ContextMenu = menu;
        soundNames = taskAlertSounds.Names;
        foreach (string name in soundNames)
        {
            var item = new MenuItem { Header = name, IsCheckable = true, Style = (Style)FindResource("SettingsConnectionMenuItem") };
            item.Click += async (_, _) =>
            {
                if (sourceClosed || picker != soundPicker || !picker.IsEnabled || !session.Current.TaskAlertSound) return;
                if (await Change(p => p with { TaskAlertSoundName = name }) != PreferencesApplyResult.Applied) return;
                if (session.Current.TaskAlertSound && (!demo || engine?.DemoAlertSound == true)) taskAlertSounds.Preview(name);
            };
            menu.Items.Add(item);
        }
        menu.Opened += (_, _) =>
        {
            string selected = TaskAlertSounds.Resolve(session.Current.TaskAlertSoundName, soundNames);
            foreach (MenuItem item in menu.Items) item.IsChecked = Equals(item.Header, selected);
        };
        picker.Click += (_, _) => menu.IsOpen = true;
        return InfoRow(title, picker);
    }
    /// The credits that count as low; empty follows a tenth of the month's credits.
    private Grid CreditsLowRow(string provider)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        var field = new TextBox { Width = 76, MaxLength = 12, TextAlignment = TextAlignment.Right, VerticalAlignment = VerticalAlignment.Center,
            Style = (Style)FindResource("SettingsPathInput"), FontSize = 12 };
        Identify(field, "settings.reminders." + provider + ".lowCredits", ui.Text("credits.reminder.low"));
        editors.Add(field); row.Children.Add(field);
        var unit = Label(ui.Text("credits.reminder.low_unit")); unit.Margin = new Thickness(6, 0, 0, 0);
        unit.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary"); row.Children.Add(unit);
        async Task Commit()
        {
            if (sourceClosed || activePane != "notifications") return;
            string text = field.Text.Trim();
            double? value = text.Length == 0 ? null
                // "1,000" is how the panel writes credits; group separators are accepted.
                : double.TryParse(text.Replace(" ", "", StringComparison.Ordinal), System.Globalization.NumberStyles.Number,
                    System.Globalization.CultureInfo.InvariantCulture, out double parsed)
                    && parsed is >= 0 and <= 1e9 ? parsed : double.NaN;
            if (value is double invalid && double.IsNaN(invalid)) { RefreshValues(); return; }
            if (value == session.Current.Credits(provider).LowCredits) return;
            await ChangeCredits(provider, choice => choice with { LowCredits = value });
        }
        field.KeyDown += async (_, e) => { if (e.Key == Key.Enter && !composing) { e.Handled = true; await Commit(); } };
        field.LostKeyboardFocus += async (_, _) => await Commit();
        var days = new TextBox(); var expiry = new CheckBox();
        reminderCreditFields[provider] = (field, expiry, days);
        return InfoRow(ui.Text("credits.reminder.low"), row, ui.Text("credits.reminder.low_info"), id: "settings.reminders." + provider + ".low");
    }

    /// Extra credits lapse at their own dates; how many days ahead count as soon is the user's.
    private Grid CreditsExpiryRow(string provider)
    {
        var (low, _, _) = reminderCreditFields[provider];
        var row = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        var days = new TextBox { Width = 44, MaxLength = 2, TextAlignment = TextAlignment.Right, VerticalAlignment = VerticalAlignment.Center,
            Style = (Style)FindResource("SettingsPathInput"), FontSize = 12 };
        Identify(days, "settings.reminders." + provider + ".expiryDays", ui.Text("credits.reminder.expiry_title"));
        editors.Add(days); row.Children.Add(days);
        var unit = Label(ui.Text("credits.reminder.days_within")); unit.Margin = new Thickness(6, 0, 12, 0);
        unit.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary"); row.Children.Add(unit);
        var expiry = new CheckBox { Style = (Style)FindResource("SettingsSwitch"), VerticalAlignment = VerticalAlignment.Center };
        Identify(expiry, "settings.reminders." + provider + ".expiry", ui.Text("credits.reminder.expiry_title"));
        editors.Add(expiry); row.Children.Add(expiry);
        async Task CommitDays()
        {
            if (sourceClosed || activePane != "notifications") return;
            if (!int.TryParse(days.Text.Trim(), out int value) || value is < 1 or > 30) { RefreshValues(); return; }
            if (value == session.Current.Credits(provider).ExpiryDays) return;
            await ChangeCredits(provider, choice => choice with { ExpiryDays = value });
        }
        days.KeyDown += async (_, e) => { if (e.Key == Key.Enter && !composing) { e.Handled = true; await CommitDays(); } };
        days.LostKeyboardFocus += async (_, _) => await CommitDays();
        expiry.Click += async (_, _) =>
        {
            if (sourceClosed || activePane != "notifications") return;
            bool on = expiry.IsChecked == true;
            await ChangeCredits(provider, choice => choice with { ExpiryReminder = on });
        };
        reminderCreditFields[provider] = (low, expiry, days);
        return InfoRow(ui.Text("credits.reminder.expiry_title"), row, ui.Text("credits.reminder.expiry_info"), id: "settings.reminders." + provider + ".expiry_row");
    }

    /// How many days ahead a Codex banked reset counts as expiring, in the same field as credits' expiry.
    private Grid ResetLeadRow()
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        var days = new TextBox { Width = 44, MaxLength = 2, TextAlignment = TextAlignment.Right, VerticalAlignment = VerticalAlignment.Center,
            Style = (Style)FindResource("SettingsPathInput"), FontSize = 12 };
        Identify(days, "settings.reminders.resetExpiryDays", ui.Text("main.notify.reset_lead"));
        editors.Add(days); row.Children.Add(days);
        var unit = Label(ui.Text("credits.reminder.days_within")); unit.Margin = new Thickness(6, 0, 0, 0);
        unit.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary"); row.Children.Add(unit);
        async Task Commit()
        {
            if (sourceClosed || activePane != "notifications") return;
            if (!int.TryParse(days.Text.Trim(), out int value) || value is < 1 or > 30) { RefreshValues(); return; }
            if (value == (session.Current.CodexResetExpiryDays ?? ResetExpiryDefaultDays)) return;
            await Change(p => p with { CodexResetExpiryDays = value });
        }
        days.KeyDown += async (_, e) => { if (e.Key == Key.Enter && !composing) { e.Handled = true; await Commit(); } };
        days.LostKeyboardFocus += async (_, _) => await Commit();
        reminderResetDays = days;
        return InfoRow(ui.Text("main.notify.reset_lead"), row, ui.Text("main.notify.reset_lead_info"), id: "settings.reminders.reset_lead");
    }
    /// Core's `ResetExpiryReminder.defaultLeadDays`, shown while no choice is saved.
    private const int ResetExpiryDefaultDays = 3;

    private FrameworkElement ReminderAmount(bool low)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        var currency = Label("¥"); currency.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary"); currency.Margin = new Thickness(0, 0, 3, 0); row.Children.Add(currency);
        var field = new TextBox { Width = 76, MaxLength = 320, TextAlignment = TextAlignment.Right, VerticalAlignment = VerticalAlignment.Center, Style = (Style)FindResource("SettingsPathInput"), FontSize = 12 };
        Identify(field, "settings.reminders." + (low ? "lowLine" : "spikeLine"), ui.Text(low ? "reminders.low_balance" : "reminders.spike"));
        field.KeyDown += async (_, e) => { if (e.Key == Key.Enter && !composing) { e.Handled = true; await CommitReminderAmount(low, field); } };
        field.LostKeyboardFocus += async (_, _) => { if (!composing) await CommitReminderAmount(low, field); };
        if (low) reminderLow = field; else reminderSpike = field;
        editors.Add(field); row.Children.Add(field); return row;
    }
    private async Task CommitReminderAmount(bool low, TextBox field)
    {
        if (synchronizing || sourceClosed || activePane != "notifications") return;
        string text = field.Text.Trim(); int index = low ? 0 : 1;
        if (reminderPendingAmount[index] == text) return;
        double? value = null;
        if (text.Length > 0)
        {
            if (!double.TryParse(text, NumberStyles.Float | NumberStyles.AllowThousands, CultureInfo.CurrentCulture, out double amount) || !double.IsFinite(amount))
            {
                reminderAmountIssue!.Text = ui.Text("windows.reminders.invalid_amount"); reminderAmountIssue.Visibility = Visibility.Visible;
                AutomationProperties.SetName(reminderAmountIssue, reminderAmountIssue.Text); AutomationProperties.SetLiveSetting(reminderAmountIssue, AutomationLiveSetting.Assertive); return;
            }
            if (amount > 0) value = amount;
        }
        reminderAmountIssue!.Visibility = Visibility.Collapsed;
        if (value == (low ? session.Current.DeepSeekLowBalanceLine : session.Current.DeepSeekSpikeLimit)) { field.Text = DeepSeekBudgetText(value); return; }
        reminderPendingAmount[index] = text;
        try
        {
            var result = await Change(p => low ? p with { DeepSeekLowBalanceLine = value } : p with { DeepSeekSpikeLimit = value });
            if (!sourceClosed && activePane == "notifications" && ReferenceEquals(field, low ? reminderLow : reminderSpike) && result != PreferencesApplyResult.Applied)
                field.Text = DeepSeekBudgetText(low ? session.Current.DeepSeekLowBalanceLine : session.Current.DeepSeekSpikeLimit);
        }
        finally { if (reminderPendingAmount[index] == text) reminderPendingAmount[index] = null; }
    }
    private void OnNotificationsChanged() { if (!sourceClosed) RefreshValues(); }
    private void RefreshReminders()
    {
        if (reminderRetention == null) return;
        var preferences = session.Current; var snapshot = engine?.LatestSnapshot;
        bool connected = engine != null && !engine.IsConnectionClosed && !providerConnectionClosed && snapshot != null;
        bool enabled = !busy && !session.RequiresRestart;
        popupSwitch!.IsChecked = preferences.IslandAlertPopups;
        reminderRetention.SelectedValue = preferences.RetentionMinutes;
        alertSoundSwitch!.IsChecked = preferences.TaskAlertSound;
        soundRow!.Visibility = preferences.TaskAlertSound ? Visibility.Visible : Visibility.Collapsed;
        soundPicker!.Content = TaskAlertSounds.Resolve(preferences.TaskAlertSoundName, soundNames);
        soundPicker.IsEnabled = enabled && soundNames.Count > 0;
        AutomationProperties.SetName(soundPicker, ui.Text("main.notify.sound") + " " + soundPicker.Content);
        bool Module(string provider) => ModuleIds.Enabled(snapshot, provider)
            ?? snapshot?.QuotaDashboard?.Providers.Any(value => value.Provider == provider) ?? preferences.ProviderModes.GetValueOrDefault(provider) != "disabled";
        var layout = ReadCompact(preferences.TaskbarMode);
        var warnings = layout.Components.FirstOrDefault(value => value.Id == "warnings");
        foreach (var pair in reminderKinds) { pair.Value.IsChecked = warnings?.Shown == true && layout.Warnings.Contains(pair.Key); pair.Value.IsEnabled = enabled && connected && warnings != null; }
        bool quota = QuotaWindowModules().Any(Module), wallet = Module("deepseek");
        reminderQuotaRows!.Visibility = quota ? Visibility.Visible : Visibility.Collapsed;
        reminderWalletRows!.Visibility = wallet ? Visibility.Visible : Visibility.Collapsed;
        reminderResetRows!.Visibility = Module("codex") ? Visibility.Visible : Visibility.Collapsed;
        if (!reminderResetDays!.IsKeyboardFocusWithin)
            reminderResetDays.Text = (preferences.CodexResetExpiryDays ?? ResetExpiryDefaultDays).ToString(System.Globalization.CultureInfo.InvariantCulture);
        reminderResetDays.IsEnabled = enabled && connected;
        // The first snapshot, or a reconnect, can bring credit modules the page was built without.
        var creditIds = (snapshot?.Modules ?? []).Where(module => module.ReportsAccountCredits == true).Select(module => module.Provider).Order().ToArray();
        if (snapshot != null && !creditIds.SequenceEqual(reminderCreditTitles.Keys.Order()) && activePane == "notifications" && !reminderRebuildPending)
        {
            reminderRebuildPending = true;
            _ = Dispatcher.InvokeAsync(() => { reminderRebuildPending = false; if (!sourceClosed && activePane == "notifications") { RebuildPane("notifications"); RefreshValues(); } });
        }
        bool credits = false;
        foreach (var pair in reminderCreditTitles)
        {
            bool on = Module(pair.Key); credits |= on;
            pair.Value.Visibility = on ? Visibility.Visible : Visibility.Collapsed;
            if (reminderCreditCards.TryGetValue(pair.Key, out var card)) card.Visibility = pair.Value.Visibility;
            if (!reminderCreditFields.TryGetValue(pair.Key, out var fields)) continue;
            var choice = preferences.Credits(pair.Key);
            if (!fields.Low.IsKeyboardFocusWithin)
                fields.Low.Text = choice.LowCredits?.ToString("0.##", System.Globalization.CultureInfo.InvariantCulture) ?? "";
            fields.Expiry.IsChecked = choice.ExpiryReminder;
            if (!fields.Days.IsKeyboardFocusWithin) fields.Days.Text = choice.ExpiryDays.ToString(System.Globalization.CultureInfo.InvariantCulture);
            fields.Low.IsEnabled = fields.Expiry.IsEnabled = fields.Days.IsEnabled = enabled && connected;
        }
        if (reminderCreditRows != null) reminderCreditRows.Visibility = credits ? Visibility.Visible : Visibility.Collapsed;
        // Only the first visible warning card carries the column labels.
        var header = quota ? reminderQuotaHeader : wallet ? reminderWalletHeader : credits ? reminderCreditHeader : null;
        foreach (var part in reminderColumns)
        {
            if (part.Parent == header) continue;
            if (part.Parent is Grid previous) previous.Children.Remove(part);
            header?.Children.Add(part);
        }
        bool system = notifications?.DesiredEnabled ?? preferences.SystemNotifications;
        foreach (var pair in reminderFollows)
            pair.Value.IsChecked = system && (pair.Key is not ("lowBalance" or "spendSpike" or "budget" or "lowCredits" or "resetExpiry") || reminderKinds.TryGetValue(pair.Key, out var bar) && bar.IsChecked == true);
        if (reminderLowValue != preferences.DeepSeekLowBalanceLine) { reminderLowValue = preferences.DeepSeekLowBalanceLine; reminderLow!.Text = DeepSeekBudgetText(reminderLowValue); }
        if (reminderSpikeValue != preferences.DeepSeekSpikeLimit) { reminderSpikeValue = preferences.DeepSeekSpikeLimit; reminderSpike!.Text = DeepSeekBudgetText(reminderSpikeValue); }
        reminderLow!.Tag = snapshot?.Wallet?.Reminders?.LowPlaceholder ?? ""; reminderSpike!.Tag = snapshot?.Wallet?.Reminders?.SpikePlaceholder ?? "";
        reminderLow.IsEnabled = reminderSpike.IsEnabled = enabled && connected && snapshot?.Wallet != null;
        notificationSwitch!.IsChecked = notifications?.DesiredEnabled ?? preferences.SystemNotifications;
        notificationSwitch.IsEnabled = enabled && notifications != null;
        string? issueKey = notifications?.Availability switch { NotificationAvailability.Denied => "windows.settings.notification_denied", NotificationAvailability.Unsupported => "windows.settings.notifications_unsupported", NotificationAvailability.Failed => "windows.settings.notifications_failed", _ => null };
        notificationIssue!.Visibility = issueKey == null ? Visibility.Collapsed : Visibility.Visible;
        notificationIssue.Text = issueKey == null ? "" : ui.Text(issueKey); AutomationProperties.SetName(notificationIssue, notificationIssue.Text);
        reminderRetention.IsEnabled = enabled;
    }
}
