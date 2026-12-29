using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace CodexPacer.Windows;

internal sealed record EngineSnapshot(
    int ProtocolVersion, string Type, ulong Sequence, bool Demo, double CapturedAt,
    IReadOnlyList<EngineTask> Tasks, IReadOnlyList<EngineRequest> Requests,
    IReadOnlyList<EngineSource> Sources, IReadOnlyList<EngineQuota> Quota,
    IReadOnlyList<EngineNotice> Notices, int RunningCount, int WaitingCount,
    double? TotalTokensPerSecond, bool RateIsFresh, EnginePresentation? Presentation = null, EngineWallet? Wallet = null,
    IReadOnlyList<EngineModule>? Modules = null, EngineQuotaDashboard? QuotaDashboard = null, IReadOnlyList<CompactWarningItem>? CompactWarnings = null,
    JsonElement? CompactContext = null, DeepSeekConnection? DeepseekConnection = null, ClaudeConnection? ClaudeConnection = null,
    ClaudeCloudConnection? ClaudeCloudConnection = null, IReadOnlyList<EngineActivityLink>? ActivityLinks = null,
    EngineNavigationFailure? NavigationError = null, IReadOnlyList<string>? OpeningActivityIDs = null, ClaudeHookSetup? ClaudeSetup = null,
    IReadOnlyList<ClaudeRemoteSetup>? ClaudeRemoteSetups = null, ConnectionPage? Connections = null, string? CodexProgressSetup = null,
    string? DeepSeekProgressSetup = null, EngineExpandedPanel? ExpandedPanel = null,
    string? WslAvailability = null,
    IReadOnlyList<EngineAccountCredits>? AccountCredits = null, CodexHooks? CodexHooks = null,
    CodexDelegationStatus? CodexDelegation = null, IReadOnlyList<EngineGroupedQuota>? GroupedQuota = null,
    EngineAlertPalette? AlertPalette = null, string? AlertTaskId = null, string? AlertNoticeId = null,
    IReadOnlyList<EngineAlertGroup>? AlertSummary = null, string? AlertAnnouncement = null);
/// Settings → Collaboration, the Claude → Codex pair: the switch, whether its
/// skill is in Pacer's Claude plugin, the user-level skill it replaces, and
/// Codex's self-check: sign-in, version, model catalog and what its own
/// configuration picks for model, effort and fast mode.
internal sealed record CodexDelegationStatus(bool Enabled, bool SkillInstalled, string? LegacySkill, bool CodexFound,
    string? Login = null, string? Version = null, bool? Checking = null, IReadOnlyList<CodexModelChoice>? Models = null, string? DefaultModel = null,
    string? DefaultEffort = null, bool? DefaultFast = null, int Limit = 3, int Pending = 0, string? RunsFolder = null, string? QuotaText = null,
    bool? SeenRun = null, bool? SeenEnded = null);
/// A model from Codex's catalog, with the efforts it supports and its own default effort.
internal sealed record CodexModelChoice(string Slug, string Name, IReadOnlyList<string>? Efforts = null, string? DefaultEffort = null);
/// State is `off`, `settingUp`, `notInstalled`, `needsApproval`, `running`, `needsCodexUpdate` or `installFailed`.
/// HookCount is the number of installed hooks. Pending counts those the user still needs to allow in Codex.
/// UpdateAvailable offers compaction hooks for a running seven-hook installation.
internal sealed record CodexHooks(string State, int? Pending = null, bool? OpensSettings = null, bool UpdateAvailable = false, int? HookCount = null, bool? ChecksOnSettingsOpen = null);
/// A module's account credits as the engine knows them, with what the bill
/// service reported; drawn the same way in Settings, Overview and the island.
internal sealed record EngineAccountCredits(string Provider, HarnessAccountCredits Credits, bool Stale,
    HarnessCreditsPresentation? Presentation = null);
/// What a credits module draws, worded by Core: the dial, the summary lines and the breakdown.
internal sealed record HarnessCreditsPresentation(HarnessCreditsDial Dial, string? Plan, IReadOnlyList<HarnessCreditsLine> Lines,
    IReadOnlyList<HarnessCreditsSection> Sections, string BarText);
/// The ring is the month's credits; Top is the days left; Badge is the extra credits, or GapLabel when there are none.
internal sealed record HarnessCreditsDial(double? Fraction, string Center, string? Top, bool TopWarns, string? Badge, string BadgeTone,
    string? GapLabel, string AccessibilityLabel);
internal sealed record HarnessCreditsLine(string Label, string Value, string? Detail, bool Warns);
internal sealed record HarnessCreditsSection(string Title, IReadOnlyList<HarnessCreditsRow> Rows);
internal sealed record HarnessCreditsRow(string Kind, string Name, string Amount, string? Date, string? Chip);
/// Core's account credits as JSON: amounts, the plan cycle and the next expiry, times in seconds since 1970.
internal sealed record HarnessAccountCredits(string State, double? Remaining, double? Total, double? Reserved, string? Plan,
    HarnessAccountCycle? Cycle = null, HarnessAccountExpiration? Expiration = null);
internal sealed record HarnessAccountCycle(double Total, double Remaining, double? Used, double? Reset);
internal sealed record HarnessAccountExpiration(double Credits, double At);
internal sealed record ConnectionPage(string State, string Title, string Detail, string Tone, int SourceCount, int SessionCount,
    bool Retry, IReadOnlyList<ConnectionSourceRow> Sources, IReadOnlyList<ConnectionHostRow> Hosts);
internal sealed record ConnectionSourceRow(string Id, string Key, string Provider, string Name, string Kind, ConnectionModule Module);
internal sealed record ConnectionHostRow(string Id, string Name, string Kind, IReadOnlyList<ConnectionModule> Modules, string? DelegationProblem = null);
internal sealed record ConnectionModule(string Id, string Key, string Provider, string Label, string State, string Tone,
    string SessionsText, int Sessions, bool RetrySetup, bool ReadsQuota);
internal sealed record ClaudeRemoteSetup(string SourceID, string Context, bool Configured, bool InFlight, bool CanRetry, string? Message, double? RetryAt);
internal sealed record ClaudeHookSetup(string State, bool HooksConfigured, bool TelemetryConfigured, bool StatusLineConfigured, bool TelemetryConflict, bool UpdateAvailable, string? LaunchMode = null,
    string? TelemetryConflictReason = null, bool? ExactRequestSpans = null)
{
    /// Speeds are estimated: Pacer kept existing telemetry settings and no exact span has arrived.
    internal bool SpeedsEstimated => TelemetryConflict && ExactRequestSpans != true;
}
internal sealed record EngineNavigationFailure(string Id, string Message);
internal sealed record EngineActivityLink(string ActivityID, string Provider, string Context);
internal sealed record EngineNavigationPlan(string Context, string Provider, string Kind, string? Url, string? WebUrl, uint? Pid, ulong? Started, string? Terminal = null, string? SshHost = null);
internal sealed record ClaudeConnection(string Context, bool WebAvailable, bool Refreshing, bool Paused, bool CanChooseOrganization, string State, string? Message);
internal sealed record ClaudeCloudConnection(string Context, bool Enabled, bool WebAvailable);
internal sealed record ClaudeAccountReport(string Context, string SelectedOrganization, IReadOnlyList<ClaudeOrganization> Organizations);
internal sealed record ClaudeOrganization(string ID, string? Name, string? Label = null);
internal sealed record DeepSeekConnection(string Context, string Source, string? Mode, bool HasKey, bool Refreshing, bool WebAvailable, DeepSeekConnectionReading Reading, DeepSeekBalanceStatus? Status = null);
internal sealed record DeepSeekBalanceStatus(string Message, string Tone, IReadOnlyList<QuotaConnectionAction> Actions);
internal sealed record ProviderHomeReport(string Provider, string Home, string EffectiveHome, string? Issue, bool Readable, string? DefaultHome = null);
internal sealed record DeepSeekConnectionReading(string Title, string Text, string Color, string DetectedText, bool Connected, bool KeyEditor, bool ShowDetection, string? Action, string? ActionLabel);
/// <param name="Path">A Claude page read's claude.ai path; null for a cookie or balance request.</param>
internal sealed record EngineHostRequest(string RequestID, string Context, bool Cancelled, string? Path = null);
internal sealed record CompactWarningItem(string Kind, string? Provider, bool Solid, string? Label, string? Symbol, string Help);

internal sealed record EngineContextLevel(long UsedTokens, long CapacityTokens, double Fraction, double MeasuredAt);
internal sealed record EngineTask(
    string Id, string Provider, string? SessionId, string? TurnId, string? ParentThreadId,
    string Title, string Source, string? SourceId, string Phase, string Stage, string StageLabel,
    string? Model, string? Effort, double? TokensPerSecond, double? RateReportedAt,
    bool RateIsFresh, bool RateIsEstimated, double? FirstTokenLatency,
    double? StartedAt, bool Unread, bool Failed, double? TurnCost, double? TurnPeakCost,
    EngineContextLevel? ContextLevel = null, double? CompactingSince = null, HistorySpeed SpeedMode = HistorySpeed.Unspecified,
    double? TurnCostUSD = null, double? TurnPeakCostUSD = null);

internal sealed record EngineRequest(string Id, string Provider, string ActivityId, string Kind, string Label, double DetectedAt);
internal sealed record EngineSource(string Id, string Provider, bool Available, string Transport, string? Reason, ConnectionFailure? Failure = null,
    string? SourceName = null, string? State = null, string? StateLabel = null, int? Sessions = null,
    IReadOnlyList<QuotaWindow>? QuotaWindows = null, bool QuotaRefreshing = false, string? QuotaError = null);
internal sealed record ConnectionFailure(string Kind, string? Method, int? Code);
internal sealed record EngineModule(string Provider, string Mode, bool? Installed, bool Enabled,
    string? DisplayName = null, string? Symbol = null, string? Status = null, HarnessUsage? Usage = null,
    bool? ProgressConnector = null, bool? HasTaskProgress = null, bool? ReportsSessionUsage = null,
    string? ProgressSetup = null, string? ProgressConnection = null, bool? ReportsAccountCredits = null,
    EngineModuleBrand? Brand = null, string? Website = null, string? Balance = null, bool? Prominent = null,
    bool? Local = null, DeepSeekWeekPresentation? Week = null, EngineModuleLaunch? Launch = null,
    HarnessProgressGuide? ProgressGuide = null, EngineStatusRow? Monitoring = null, EngineStatusRow? Account = null,
    EngineQuotaGroups? QuotaGroups = null, bool? ApplicationInstalled = null,
    IReadOnlyList<string>? ProgressApprovals = null, PendingGuideFloat? PendingFloat = null,
    MissedProgressConversation? MissedProgressConversation = null, bool? KeepsRunningInBackground = null)
{
    /// Found on this computer or turned on explicitly. Older engines send
    /// nothing, so their modules stay listed.
    internal bool IsProminent => Prominent ?? true;
    internal bool? HasApplication => ApplicationInstalled ?? Installed;

    internal ProgressGuideFloatTrigger? GetProgressGuideFloatTrigger(IReadOnlySet<string> shownApprovals,
        IReadOnlySet<string> shownMisses, bool active, bool ringEnabled, bool demo, bool guideDemo)
    {
        if (!active || !ringEnabled || (demo && !guideDemo) || !Enabled || Provider != "antigravity"
            || ProgressGuide is not { Stage: not "ready" } guide) return null;
        if (guide.FloatPicture == "antigravityApproval" && ProgressApprovals is { } approvals
            && approvals.Any(id => !shownApprovals.Contains(id))) return new(approvals, null);
        if (guide.Stage == "conversationMissedTool" && MissedProgressConversation is { } missed
            && !shownMisses.Contains(missed.Id)) return new([], missed.Id);
        return null;
    }

    internal string ProgressAttentionTitle(string summary)
    {
        string name = DisplayName ?? Provider;
        return summary.Contains(name, StringComparison.Ordinal) ? summary : name + " · " + summary;
    }
}
internal sealed record ProgressGuideFloatTrigger(IReadOnlyList<string> ApprovalIds, string? MissedConversationId)
{
    internal void Remember(HashSet<string> shownApprovals, HashSet<string> shownMisses)
    {
        if (MissedConversationId is { } id) shownMisses.Add(id);
        else shownApprovals.UnionWith(ApprovalIds);
    }
}
internal sealed record MissedProgressConversation(string Id,
    [property: JsonConverter(typeof(SwiftDateConverter))] DateTimeOffset FirstInputAt);

// Swift's default JSONEncoder writes Date as seconds since 2001-01-01 UTC.
internal sealed class SwiftDateConverter : JsonConverter<DateTimeOffset>
{
    private static readonly DateTimeOffset Epoch = new(2001, 1, 1, 0, 0, 0, TimeSpan.Zero);

    public override DateTimeOffset Read(ref Utf8JsonReader reader, Type type, JsonSerializerOptions options)
    {
        if (reader.TokenType != JsonTokenType.Number || !reader.TryGetDouble(out var seconds) || !double.IsFinite(seconds))
            throw new JsonException("Expected seconds since the Swift reference date.");
        try { return Epoch.AddSeconds(seconds); }
        catch (ArgumentOutOfRangeException error) { throw new JsonException("Swift date is out of range.", error); }
    }

    public override void Write(Utf8JsonWriter writer, DateTimeOffset value, JsonSerializerOptions options) =>
        writer.WriteNumberValue((value - Epoch).TotalSeconds);
}
/// A row of a module page's Status card, worded by Core: state, tone
/// (`positive`, `neutral`, `attention`), text, a line under it and one action.
internal sealed record EngineStatusRow(string State, string Tone, string Text, string? Detail = null, string? Action = null);
/// The progress ring card for a module whose app must trust Pacer's tool, worded by Core.
internal sealed record HarnessProgressGuide(string Stage, string Chip, string Tone, IReadOnlyList<HarnessProgressStep> Steps,
    string? Line, string? Action, string? ActionTitle, bool Attention, string? Summary, bool Waiting, string Info,
    string? WaitingText = null, string? Picture = null, string? FloatTitle = null, string? FloatNext = null,
    string? FloatPicture = null, AntigravityApprovalCard? ApprovalCard = null, string? Example = null);
internal sealed record PendingGuideFloat(string Title, string Next);
internal sealed record AntigravityApprovalCard(string Permission, string Title, string Resource, string Once, string Conversation,
    string Always, string Deny, string No, string NoHint, string Skip, string Submit);
internal sealed record HarnessProgressStep(string Title, string State, string? Detail = null);
internal sealed record EngineGroupOption(string Id, string Label);
internal sealed record EngineQuotaGroups(string DefaultsKey, string Title, IReadOnlyList<EngineGroupOption> Options, string Selected);
internal sealed record EngineModuleBrand(string Dark, string Light, double AccentLift, double AccentLuminance);
internal sealed record EngineModuleLaunch(string Scheme, string Publisher, IReadOnlyList<string> Executables, string? ConnectorsPath);
internal sealed record HarnessUsage(int? ContextUsed, int? ContextCapacity, double? SessionCredits, double MeasuredAt);
internal sealed record CodexSourceCandidate(string Path, string Source, string Label);
internal sealed record CodexSourceReport(string Executable, string? SelectedExecutable, string? ExecutableIssue,
    IReadOnlyList<CodexSourceCandidate> Candidates, string Home, string EffectiveHome, string? HomeIssue, string HistoryTitle);
internal sealed record EngineQuotaDashboard(int SchemaVersion, DashboardLayout Split, DashboardLayout Classic, IReadOnlyList<DashboardProvider> Providers, LegacyQuotaDashboard? LegacyCodex = null);
internal sealed record LegacyQuotaDashboard(bool Fresh, string FreshnessText, string Help, IReadOnlyList<LegacyQuotaBucket> Buckets);
internal sealed record LegacyQuotaBucket(string Id, string? Title, IReadOnlyList<LegacyQuotaWindow> Windows);
internal sealed record LegacyQuotaWindow(string Id, string Label, double? RemainingPercent, double? RemainingTimePercent,
    double? PacePercent, string ValueText, string Countdown, string ResetDate, string PaceText, string AccessibilityLabel);
internal sealed record DashboardLayout(string Kind, IReadOnlyList<DashboardSlot> Slots, int? Columns = null);
internal sealed record DashboardSlot(string Provider, string? Period, bool IdentifiesProvider, string Id, string Title);
internal sealed record DashboardProvider(string Provider, DashboardReading FiveHour, DashboardReading Weekly, QuotaConnectionStatus? Status = null, QuotaHistoryPresentation? History = null, IReadOnlyList<GroupWeek>? GroupWeeks = null, string? UsageSummary = null);
internal sealed record GroupWeek(string Id, string Title, string Remaining, QuotaChartPresentation? Chart);
internal sealed record QuotaHistoryPresentation(string Title, string? SourceText, string FreshnessText, bool NotUpdated, string? ErrorText, string? Placeholder,
    QuotaChartPresentation? Chart, IReadOnlyList<LegacyQuotaBucket> Buckets, QuotaAccountPresentation? Account, string? Warning, string RefreshTitle, bool Refreshing);
internal sealed record QuotaAccountPresentation(string Context, string ResetText, bool ExpirySoon, string ExpiryDescription,
    string ResetsAccessibility, string BalanceText, string BalanceAccessibility, string? DetailMessage, IReadOnlyList<QuotaAccountExpiry> Expiries,
    string? NonExpiringText, string? UnknownText, string? TimeZoneText, string? NextExpiryText = null, string? PanelText = null,
    string? PanelCountText = null, string? PanelTimeText = null);
internal sealed record QuotaAccountExpiry(double Timestamp, string DateText, string CountText, string AccessibilityLabel, string RemainingText = "", bool Soon = false);
internal sealed record QuotaConnectionStatus(string State, string? Message, IReadOnlyList<QuotaConnectionAction> Actions);
internal sealed record QuotaConnectionAction(string Kind, string Title, bool Enabled);
internal sealed record QuotaChartPresentation(string Language, double StartedAt, double ResetsAt, string StartText, string EndText,
    IReadOnlyList<QuotaChartPoint> Points, IReadOnlyList<QuotaChartExpiry> Expiries, bool HasPartialExpiryDetails, string AccessibilityLabel, string LineHelp);
internal sealed record QuotaChartPoint(double Timestamp, double Fraction, double Remaining, string DateText, string ValueText, string AccessibilityLabel);
internal sealed record QuotaChartExpiry(double Timestamp, double Fraction, int Count, string DateText, string CountText, string AccessibilityLabel);
internal sealed record QuotaChartMarker(double Id, double X, double DateX, double Width, int Count, string? CountText,
    string Title, IReadOnlyList<QuotaChartExpiry> Details, string? MoreText, string AccessibilityLabel);
internal sealed record DashboardReading(string Provider, string Period, string Availability, string? WindowID, int? DurationMinutes,
    double? ResetsAt, double? CapturedAt, string? BucketName, double? RemainingPercent, double? RemainingTimePercent, double? PacePercent,
    string ValueText, string TimeText, string Countdown, string ResetDate, string? ResetMoment, string FreshnessText, string? SourceText,
    string? Verdict, string? VerdictText, bool Pressing, string? ProjectionText, string? ProjectionInline, bool ProjectionWarns,
    string? OtherPeriodText, string SplitHelp, string ClassicHelp, string AccessibilityLabel, string ClassicAccessibilityLabel,
    string PaceText = "—", string? ResetAtText = null, bool ProjectionEarly = false);
internal sealed record EngineQuotaBucket(string Id, string? Name, IReadOnlyList<QuotaWindow> Windows);
internal sealed record EngineGroupedQuota(string Provider, double CapturedAt, string? AccountScope, IReadOnlyList<EngineQuotaBucket> Buckets);
internal sealed record EngineQuota(string Provider, double CapturedAt, bool Stale, IReadOnlyList<QuotaWindow> Windows);
internal sealed record QuotaWindow(string Id, string Label, double? RemainingPercent, double? RemainingTimePercent,
    double? PacePercent, int? DurationMinutes, double? ResetsAt, string? Countdown = null,
    string? Verdict = null, string? VerdictText = null, bool Pressing = false, string ValueText = "—");
internal sealed record EngineAlertRule(int Rgb, double Opacity);
internal sealed record EngineAlertTone(IReadOnlyDictionary<string, int> Tints, int Primary, int Wing,
    int Secondary, int Tertiary, int Quaternary, EngineAlertRule ColumnRule, EngineAlertRule SummaryRule);
internal sealed record EngineAlertPalette(EngineAlertTone Light, EngineAlertTone Dark);
internal sealed record EngineAlertGroup(string Kind, int Count, string Text);
internal sealed record EngineAlertColumn(string Kind, string? Text = null, string? Effort = null);
internal sealed record EngineTaskAlert(string Kind, string TaskId, string Layout, string Name, string Module,
    string App, string Status, string Announcement, double Date, IReadOnlyList<EngineAlertColumn> Columns,
    bool ProjectsHidden, IReadOnlyList<EngineAlertGroup>? InitialSummary = null, string? AlertAnnouncement = null, double NotchWidth = 0);

internal sealed record EngineNotice(string Id, string Kind, string Title, string Detail, string? Category = null, string? Body = null,
    string? PrivateBody = null, IReadOnlyList<EngineNoticeAction>? Actions = null, EngineNoticeAction? DefaultAction = null, string? TaskRowId = null,
    EngineTaskAlert? Alert = null)
{
    internal string? EndedRowId(EngineSnapshot snapshot)
    {
        if (Kind is not ("completed" or "interrupted") || snapshot.Presentation is not { } panel) return null;
        string? legacyTransition = null;
        string? rowId = Alert?.TaskId ?? TaskRowId;
        if (rowId is null)
        {
            // Protocol 1 originally sent only AttentionPolicy's activity:turn:kind:timestamp ID.
            int separator = Id.LastIndexOf(':');
            if (separator < 0 || !double.TryParse(Id.AsSpan(separator + 1),
                NumberStyles.AllowDecimalPoint | NumberStyles.AllowLeadingSign | NumberStyles.AllowExponent,
                CultureInfo.InvariantCulture, out var time) || !double.IsFinite(time)) return null;
            legacyTransition = Id[..separator];
        }
        string? root = null;
        foreach (var task in snapshot.Tasks)
        {
            if (task.ParentThreadId is not null || task.Phase != Kind) continue;
            bool matches = rowId is not null ? rowId == task.Id : legacyTransition == $"{task.Id}:{task.TurnId}:{Kind}";
            if (!matches) continue;
            if (root is not null) return null;
            root = task.Id;
        }
        return root is not null && panel.Rows.Any(row => row.Id == root && row.Phase == Kind) ? root : null;
    }
}
internal sealed record EngineNoticeAction(string Kind, string Title, string? Reference = null);
internal sealed record EngineNotificationActivation(string Kind, EngineActivityLink? Link);

internal sealed record EnginePresentation(IReadOnlyList<EngineTaskRow> Rows, int PageSize, int RowCapacity,
    int PageCount, EngineHeader Header, string? TaskCountText = null, bool? CanMarkRead = null);
internal sealed record EngineTaskRow(string Id, string Provider, string Title, string Status,
    string? Source, string? SourceLabel, string? SourceKind, string Phase, string Symbol, string? Attention,
    string Model, string? Effort, double? TokensPerSecond, bool RateIsFresh, string? RatePlaceholder,
    string? TurnTime, int Subagents, bool Unread, bool Failed, bool Dimmed, string? Cost, bool PeakCost, string? RateText = null, string? SubagentText = null,
    string? ProgressState = null, double? ProgressFraction = null, bool? ProgressStale = null, string? ProgressText = null,
    string? ProgressMode = null, string? DelegatedText = null, IReadOnlyList<EngineTaskRow>? Delegations = null,
    string? ParentID = null, bool? CanStop = null, IReadOnlyList<IReadOnlyList<string>>? DetailLines = null,
    string? DelegationsFolded = null,
    // Its subagents as dots, every one, most urgent first (attention, running, failed, completed), and what
    // they read aloud; a row draws as many as fit. Its subagent lines while it works, and the rest folded under them.
    IReadOnlyList<string>? SubagentDots = null, string? SubagentDotsText = null,
    IReadOnlyList<EngineSubagentLine>? SubagentLines = null, string? SubagentsFolded = null,
    // On a Codex for Claude run's row: its mode as a tag (task, review, follow-up).
    string? ModeTag = null, EngineContextLevel? ContextLevel = null, double? CompactingSince = null,
    HistorySpeed SpeedMode = HistorySpeed.Unspecified, int? IslandDelegationCount = null);
/// One subagent under its task: its own row for the icon and ring, its state
/// (running, approval, input, completed, failed, stopped, unknown), its speed while it writes,
/// and its time or how it ended. Its line shows its type and name as tags, its title,
/// then its speed, state, time and model.
internal sealed record EngineSubagentLine(EngineTaskRow Row, string State, string? RateText, bool RateIsFresh, string Detail, string AccessibilityText,
    string? TypeTag = null, string? NameTag = null, string? Title = null, string? Model = null, string? StatusText = null, string? Time = null)
{
    internal bool IsActive => State is "running" or "approval" or "input";
}
internal sealed record EngineHeader(int ActiveCount, string? CoreSymbol, IReadOnlyDictionary<string, int> Orbit,
    string? Attention, string? Ending, string? EndingProvider, bool EndingIsCore, string? ActiveCountText = null,
    double? ProgressFraction = null, bool? ProgressLongStep = null, bool? ProgressStale = null,
    IReadOnlyList<EngineTaskShare>? ProgressTasks = null, double? ProgressAverage = null, bool? ProgressAverageStale = null,
    string? ProgressAverageProvider = null, int? ProgressReported = null, bool? ProgressSegments = null, int? DelegatedRunning = null,
    string? DelegatedText = null);
// One running task's share of the badge's multi-task ring, with the Codex for Claude runs working for it.
internal sealed record EngineTaskShare(string Provider, double? Fraction, bool Stale, int? Helpers = null);
internal sealed record WalletSpan(double Start, double End);
internal sealed record EngineWallet(string State, double? Balance, string Whole, string Cents, string Subtitle,
    string? Compact, IReadOnlyList<double> Hourly, IReadOnlyList<WalletSpan> Peak, double Angle, bool PeakNow,
    double Today, double Elsewhere, double? AverageDaily, double? RunwayDays, DeepSeekDialPresentation? Dial = null, DeepSeekSoloPresentation? Solo = null, DeepSeekSettingsReading? Settings = null,
    DeepSeekAlertPresentation? Alert = null, ReminderReading? Reminders = null, string? Currency = null, string? Symbol = null)
{
    internal const string DefaultSymbol = "¥";
    internal bool UsesUSD => Currency == "usd" || Currency == null && Symbol == "$";
    internal string CurrencySymbol => Symbol ?? (UsesUSD ? "$" : DefaultSymbol);
}
internal sealed record ReminderReading(string LowPlaceholder, string SpikePlaceholder, string? LowDetail = null, string? SpikeDetail = null);
internal sealed record DeepSeekAlertPresentation(string Kind, string? BudgetKind, bool Solid, string? Label, string? Symbol, string Help);
internal sealed record DeepSeekSettingsReading(double SuggestedDaily, double SuggestedWeekly, string? DailyReference, string? WeeklyReference,
    string? BalanceText, string? RunwayText, string? CompactBudgetKind, double? CompactBudgetPercent, bool CompactBudgetDimmed, string? ConnectionText = null,
    IReadOnlyList<WalletSpan>? PricingSpans = null, string? PricingNote = null);
internal sealed record DeepSeekDialPresentation(string Subtitle, string SubtitleTone, string BalanceTone, string SegmentTone,
    bool DimmedFace, bool StaleCaption, string? ConnectTitle, string Freshness, string Help, string AccessibilityLabel, string PeakHelp, string? PeakText);
internal sealed record DeepSeekSoloPresentation(string TodayLabel, string TodayText, string TodayHelp, string? PeakUntil,
    DeepSeekSpeedPresentation? Speed, DeepSeekDistribution? Distribution, DeepSeekWeekPresentation? Week, IReadOnlyList<DeepSeekBudgetPresentation> Budgets);
internal sealed record DeepSeekSpeedPresentation(string Label, IReadOnlyList<double> Fractions, double? LineFraction,
    string RateText, bool Spiking, string Help, string AccessibilityLabel);
internal sealed record DeepSeekDistribution(string Title, IReadOnlyList<DeepSeekPart> Parts, string UsageTitle, string UsageHelp);
internal sealed record DeepSeekPart(string Title, string AmountText, double Fraction, double Opacity, bool Elsewhere, string Help);
internal sealed record DeepSeekWeekPresentation(string Title, string? LineText, double? LineFraction, IReadOnlyList<DeepSeekDay> Days, string AccessibilityLabel);
internal sealed record DeepSeekDay(double Timestamp, string Label, bool Today, double WithinFraction, double OverFraction, string Help);
internal sealed record DeepSeekBudgetPresentation(string Kind, string Label, double Fraction, double? TimeFraction,
    double? PacePercent, string PaceText, string? Verdict, string? VerdictText, bool Exceeded, bool Pressing, string Whole,
    string Cents, string Countdown, string ResetText, string? ProjectionText, bool ProjectionWarns, string Help, string SpentText);
