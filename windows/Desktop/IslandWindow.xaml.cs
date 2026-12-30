using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Imaging;
using System.Windows.Threading;

namespace CodexPacer.Windows;

public partial class IslandWindow : Window
{
    private readonly EngineClient engine;
    private readonly bool chinese, demo;
    private readonly UiText ui;
    private int position;
    private int displayMode;
    private string expandedQuotaStyle = "split";
    private string deepseekPanelStyle = "detailed";
    private readonly WindowsDesktopApplications? desktopApplications;
    private readonly Func<EngineNavigationPlan, EngineTaskRow, Task<bool>> openConversation;
    private readonly HarnessAccounts? harnessAccounts;
    private readonly HashSet<string> openingActivityContexts = [];
    private readonly Func<bool>? canConnectDeepSeekWeb;
    private bool showAppButtons = true;
    private bool harnessAvailable;
    private string appButtonsSignature = "";
    private string appAvailabilitySignature = "";
    private double nextAppAvailabilityScan;
    private readonly bool? animationOverride;
    private readonly Func<double>? presentationClock;
    private bool AnimationsEnabled => animationOverride ?? appearance.Current.Animations;
    private readonly DispatcherTimer collapse = new() { Interval = TimeSpan.FromMilliseconds(400) };
    private bool navigationErrorShown;
    private string? navigationFailureID;
    private readonly Queue<string> interactionTrace = new();
    private NativeMotion motion;
    private readonly NativeLayout geometry;
    private readonly Func<(MotionBounds Screen, MotionBounds WorkArea)>? screenGeometry;
    private bool pinned, expanded, rendering, presentationStopped;
    // Null for other pins. A click-open with no foreground window still dismisses on deactivation.
    private IntPtr? foregroundBeforeBarClick;
    private bool updateInputSuspended;
    internal void SetUpdateInputSuspended(bool value)
    {
        updateInputSuspended = value;
        if (value) { CancelTaskbarPreparation(); DismissAlert(); CancelMove(); collapse.Stop(); MoreButton.ContextMenu.IsOpen = false; SetPinned(false); SetExpanded(false); }
        else QueueTaskbarPreparation();
        IsHitTestVisible = !value;
    }
    private bool renderCallback;
    private int motionRevision;
    private double transitionStarted, measuredRowsWidth;
    private int renderedFrames;
    private double lastRenderedAt;
    private double worstRenderMilliseconds, totalRenderMilliseconds, worstFrameIntervalMilliseconds;
    private double boundsMilliseconds, visualsMilliseconds, layoutMilliseconds;
    private MotionFrame lastFrame;
    internal string PresentationDiagnostics => $"rendering={rendering}, frames={renderedFrames}, sinceLast={Clock() - lastRenderedAt:0.000}, sinceStart={Clock() - transitionStarted:0.000}, renderMeanMs={totalRenderMilliseconds / Math.Max(1, renderedFrames):0.00}, renderWorstMs={worstRenderMilliseconds:0.00}, frameWorstIntervalMs={worstFrameIntervalMilliseconds:0.00}, boundsTotalMs={boundsMilliseconds:0.00}, visualsTotalMs={visualsMilliseconds:0.00}, layoutTotalMs={layoutMilliseconds:0.00}, renderTier={RenderCapability.Tier >> 16}, target={destination}, expanded={expanded}, requested={Width}x{Height}, actual={ActualWidth}x{ActualHeight}, shell={Shell.ActualWidth}x{Shell.ActualHeight}, callback={renderCallback}, last={lastFrame}, interactions=[{string.Join("; ", interactionTrace)}]";
    private EngineSnapshot? latest;
    private IslandLayout layout;
    private MotionBounds destination;
    private MotionBounds surfaceBounds;
    private (bool OpensUp, double Y)? expansionAnchor;
    private MotionRest destinationRest = MotionRest.Bar;
    internal int DestinationAnchor { get; private set; }
    private bool reducedHandleTransition;
    private int page;
    private RevealHost? currentPage;
    private readonly List<AnimationLease> pageClocks = [];
    private Point? pointerDown;
    private IReadOnlyList<EngineTaskRow> rows = [];
    internal bool AllowClose { get; set; }
    internal event Action? QuitRequested;
    internal event Action? SettingsRequested;
    internal event Action<string>? ProviderSettingsRequested;
    /// The reset capsule under Codex's quota asks for History with the deadlines showing.
    internal event Action? ResetExpiriesRequested;
    internal event Action<string>? DeepSeekWebSignInRequested;
    internal event Action<MotionFrame>? FrameApplied;

    internal IslandWindow(EngineClient engine, bool demo, bool chinese, int position = 0, bool? animationOverride = null, WindowsDesktopApplications? desktopApplications = null, int displayMode = 0, Func<bool>? canConnectDeepSeekWeb = null,
        Func<EngineNavigationPlan, EngineTaskRow, Task<bool>>? openConversation = null,
        Func<(MotionBounds Screen, MotionBounds WorkArea)>? screenGeometry = null,
        Func<IBackdropSystemSource>? backdropSystemFactory = null, Func<Window, ICompositionBackdrop>? backdropFactory = null,
        Func<IDisplayTopologySource>? displayTopologyFactory = null, ISystemAppearanceSource? appearanceSource = null,
        DisplayPresence? presence = null, HarnessAccounts? harnessAccounts = null, Func<double>? presentationClock = null,
        TaskAlertSounds? taskAlertSounds = null)
    {
        InitializeComponent();
        if (PresentationTestDisplay.Current != null)
        {
            MoreButton.ContextMenu.PlacementTarget = MoreButton;
            MoreButton.ContextMenu.Placement = System.Windows.Controls.Primitives.PlacementMode.Bottom;
        }
        Icon = BitmapFrame.Create(new Uri(Path.Combine(AppContext.BaseDirectory, "Assets/Pacer.ico"), UriKind.Absolute));
        this.engine = engine; this.chinese = chinese; this.demo = demo; this.position = position;
        this.taskAlertSounds = taskAlertSounds ?? TaskAlertSounds.SystemSounds;
        if (displayMode is < 0 or > 2) throw new ArgumentOutOfRangeException(nameof(displayMode));
        this.displayMode = displayMode;
        this.desktopApplications = desktopApplications;
        this.canConnectDeepSeekWeb = canConnectDeepSeekWeb;
        this.openConversation = openConversation ?? OpenConversationAsync;
        this.harnessAccounts = harnessAccounts;
        if (harnessAccounts != null) harnessAccounts.Changed += UpdateHarnessAccount;
        this.screenGeometry = screenGeometry;
        this.backdropSystemFactory = backdropSystemFactory; this.backdropFactory = backdropFactory;
        ui = UiText.For(chinese);
        Language = PacerFonts.RenderingLanguage(ui);
        if (animationOverride != null && !demo) throw new ArgumentException("Synthetic motion overrides require demo mode.");
        this.animationOverride = animationOverride;
        this.presentationClock = presentationClock;
        InitializeAppearance(appearanceSource);
        InitializePresence(presence);
        string directory = Path.Combine(AppContext.BaseDirectory, "Engine");
        geometry = new NativeLayout(directory);
        displays = displayTopologyFactory?.Invoke() ?? new WindowsDisplayTopology(action => Dispatcher.BeginInvoke(action, DispatcherPriority.ContextIdle));
        displays.Changed += DisplayTopologyChanged;
        layout = MeasureLayout(LayoutBounds(), 404, 402, 160, false);
        destination = layout.Target;
        surfaceBounds = destination;
        Left = destination.X; Top = destination.Y; Width = destination.Width; Height = destination.Height;
        Shell.Width = destination.Width; Shell.Height = destination.Height;
        DestinationAnchor = layout.MotionAnchor;
        motion = new NativeMotion(directory, destination, position: DestinationAnchor);
        DemoTag.Visibility = demo ? Visibility.Visible : Visibility.Collapsed;
        TasksTitle.Text = ui.Text("layout.group.tasks"); QuotaTitle.Text = ui.Text("layout.group.quota_balance"); DemoLabel.Text = ui.Text("demo.label");
        SetButtonName(MarkReadButton, ui.Text("activity.mark_all_read")); SetButtonName(PinButton, ui.Text("common.pin")); SetButtonName(MoreButton, ui.Text("common.more"));
        SetButtonName(PreviousPage, ui.Text("activity.previous_page")); SetButtonName(NextPage, ui.Text("activity.next_page"));
        SetButtonName(SettingsButton, ui.Text("common.settings")); SetButtonName(RecenterButton, ui.Text("appearance.position_reset"));
        SetButtonName(HiddenAction, ui.Text("layout.collapsed"), tooltip: false);
        hiddenDwell.Tick += HiddenDwellElapsed;
        alertDeadline.Tick += AlertDeadlineElapsed;
        AutomationProperties.SetName(ExpandedScroll, ui.Text("activity.task_list"));
        RefreshMenu.Header = ui.Text("common.refresh"); QuitMenu.Header = ui.Text("common.quit"); SettingsMenu.Header = ui.Text("common.settings");
        InitializeMove();
        // Hover and connection errors can expand the HWND before the first
        // engine snapshot. Give every measured lane a real initial value.
        InitializeCompactBar(); PaceBadges();
        TasksCount.Text = "0"; MarkReadButton.IsEnabled = false;
        // Closing under the pointer can still raise a leave that starts the timer.
        collapse.Tick += (_, _) =>
        {
            collapse.Stop();
            if (alertHoverBounds != null && (AlertHoverArea.IsMouseOver || Shell.IsMouseOver)) return;
            if (!presentationStopped && !pinned) SetExpanded(false);
        };
        // The open menu holds the pointer, so leaving the island meanwhile raised no leave event.
        MoreButton.ContextMenu.Closed += (_, _) => Dispatcher.BeginInvoke(() =>
        {
            if (InTaskbarMode) { if (!IsActive) TaskbarDeactivated(Environment.TickCount64); }
            else if (!presentationStopped && move == null && IsVisible && !pinned && expanded && !IsMouseOver) collapse.Start();
        }, DispatcherPriority.Input);
        engine.Snapshot += QueueSnapshot;
        engine.TaskAlertSound += PlayTaskAlertSound;
        engine.Status += value => Dispatcher.InvokeAsync(() => SetStatus(ui.Text(value == "engineStopped" ? "windows.connection.closed" : "windows.connection.refresh_failed")));
        ShellProjection.Changed += OnShellProjectionChanged;
        Loaded += (_, _) => { if (!InTaskbarMode) OnShellProjectionChanged(""); };
        Closing += OnClosing;
        Deactivated += (_, _) =>
        {
            if (InTaskbarMode) TaskbarDeactivated(Environment.TickCount64);
            else if (foregroundBeforeBarClick.HasValue && !presentationStopped && move == null && !MoreButton.ContextMenu.IsOpen)
            { SetPinned(false); SetExpanded(false); }
        };
        Closed += (_, _) => StopPresentation();
        IsVisibleChanged += (_, _) =>
        {
            if (TaskbarPreparing) return;
            Shell.IsEnabled = IsVisible;
            MoreButton.ContextMenu.IsEnabled = IsVisible;
            if (!IsVisible) MoreButton.ContextMenu.IsOpen = false;
            if (presentationStopped) return;
            if (!IsVisible)
            {
                if (InTaskbarMode) { ResetTaskbarFace(); if (!replacingTaskbarFace) ClearAlertViews(); }
                ClearAlertHoverArea(); if (!replacingTaskbarFace) DismissAlert();
                CancelMove(); if (CancelHiddenHover()) Relayout(); StopRendering(); FinishPageTransition(); UpdateCompactBar(); decoration?.Conceal();
            }
            else if (!InTaskbarMode) { UpdateCompactBar(); StartRendering(); if (lastFrame.Window.Width > 0) UpdateDecoration(lastFrame); }
            if (!InTaskbarMode || !IsVisible) RefreshRowMotion();
            if (InTaskbarMode && !IsVisible) { RefreshPanelRotations(); QueueTaskbarPreparation(); }
            SyncBackdrop();
        };
        ApplyPresentationLayout();
        InitializeBackdrop(); WindowRendering.KeepUnminimized(this);
        InitializeOcclusion();
        Loaded += (_, _) => QueueDisplayRefresh();
    }
    protected override AutomationPeer OnCreateAutomationPeer() => new IslandWindowAutomationPeer(this);
    protected override void OnContentRendered(EventArgs e)
    {
        // WPF's default handler restores the window's saved focus.
        if (!TaskbarPreparing) base.OnContentRendered(e);
    }
    internal Rect VisibleScreenBounds
        => IsVisible && !TaskbarPreparing ? PresentationScreenBounds : Rect.Empty;
    private Rect PresentationScreenBounds
    {
        get
        {
            if (PresentationSource.FromVisual(this) == null) return Rect.Empty;
            var point = Shell.PointToScreen(new Point()); var dpi = VisualTreeHelper.GetDpi(this);
            return new(point.X, point.Y, Shell.ActualWidth * dpi.DpiScaleX, Shell.ActualHeight * dpi.DpiScaleY);
        }
    }
    internal double VisibleWidth => Shell.ActualWidth;
    internal double VisibleHeight => Shell.ActualHeight;
    // Only the first toolbar row shows hover tooltips; the rest of the island
    // keeps its descriptions for screen readers alone.
    private static void SetButtonName(Button button, string title, bool tooltip = true)
    { button.ToolTip = tooltip ? title : null; AutomationProperties.SetName(button, title); }
    private void OnShellProjectionChanged(string method)
    {
        if (method.Length > 0 && method != "projectCompactBar") return;
        _ = Dispatcher.InvokeAsync(() =>
        {
            if (presentationStopped || !UpdateCompactBar(projectionOnly: true)) return;
            // A new value can redraw inside the same footprint without measuring the panel again.
            var size = MeasureCompactBar();
            if (laidOutCompactSize != size) Relayout(compactSize: size);
        });
    }
    internal void SetStatus(string value)
    {
        if (presentationStopped) return;
        navigationErrorShown = false;
        StatusLabel.Text = value; StatusLabel.Visibility = string.IsNullOrEmpty(value) ? Visibility.Collapsed : Visibility.Visible;
        taskbarPreparedSize = null;
        if (!InTaskbarMode) Reveal();
        Relayout();
    }
    private void ShowNavigationError(string value)
    {
        if (presentationStopped) return;
        _ = ReportNavigationFailureAsync(value);
    }
    private async Task ReportNavigationFailureAsync(string value, string? context = null)
    {
        try { await engine.SendAsync(context == null ? "showNavigationError" : "failActivityOpen", new { context, navigationMessage = value }); }
        catch (Exception error) when (error is IOException or OperationCanceledException or InvalidOperationException)
        { if (!presentationStopped && (context == null || latest?.ActivityLinks?.Any(link => link.Context == context) == true)) SetStatus(value); }
    }
    private void ApplyNavigationFailure(EngineNavigationFailure? failure)
    {
        if (failure == null) { navigationFailureID = null; ClearNavigationError(); return; }
        if (navigationFailureID == failure.Id) return;
        navigationFailureID = failure.Id; navigationErrorShown = true;
        StatusLabel.Text = failure.Message; StatusLabel.Visibility = Visibility.Visible;
        SetExpanded(true);
    }
    private void ClearNavigationError()
    {
        if (!navigationErrorShown || presentationStopped) return;
        navigationErrorShown = false; StatusLabel.Text = ""; StatusLabel.Visibility = Visibility.Collapsed; Relayout();
    }
    internal void CapturePreview(string path)
    {
        if (!demo) throw new InvalidOperationException("Only synthetic demo views can be exported.");
        if (rendering || renderCallback || !lastFrame.Finished) throw new InvalidOperationException("Wait for the actual window to settle before exporting it.");
        UpdateLayout();
        var visual = (FrameworkElement)Content;
        var viewport = new Rect(ShellOffset.X, ShellOffset.Y, Shell.ActualWidth, Shell.ActualHeight);
        var dpi = VisualTreeHelper.GetDpi(this);
        RenderTargetBitmap Bitmap(double resolution)
        {
            var bitmap = new RenderTargetBitmap((int)Math.Ceiling(viewport.Width * resolution / 96),
                (int)Math.Ceiling(viewport.Height * resolution / 96), resolution, resolution, PixelFormats.Pbgra32);
            var drawing = new DrawingVisual();
            using (var context = drawing.RenderOpen())
            {
                var brush = new VisualBrush(visual) { ViewboxUnits = BrushMappingMode.Absolute, Viewbox = viewport,
                    ViewportUnits = BrushMappingMode.Absolute, Viewport = new Rect(0, 0, viewport.Width, viewport.Height), Stretch = Stretch.Fill };
                context.DrawRectangle(brush, null, new Rect(0, 0, viewport.Width, viewport.Height));
            }
            bitmap.Render(drawing); return bitmap;
        }
        void Save(RenderTargetBitmap bitmap, string target)
        {
            var encoder = new PngBitmapEncoder(); encoder.Frames.Add(BitmapFrame.Create(bitmap));
            using var output = File.Create(target); encoder.Save(output);
        }
        // Export logical points for comparison, plus the actual window DPI.
        // A logical export does not claim a real 100% display-setting check.
        var image = Bitmap(96); Save(image, path);
        string nativePath = Path.Combine(Path.GetDirectoryName(path)!, Path.GetFileNameWithoutExtension(path) + "-native-dpi.png");
        Save(Bitmap(dpi.PixelsPerInchX), nativePath);
        _ = new Typeface(PacerFonts.Interface, FontStyles.Normal, FontWeights.SemiBold, FontStretches.Normal).TryGetGlyphTypeface(out var resolvedFont);
        File.WriteAllText(Path.ChangeExtension(path, ".json"), JsonSerializer.Serialize(new
        {
            schemaVersion = 1, syntheticOnly = true, acceptance = "pending", fixtureClock = latest?.CapturedAt,
            expandedQuotaStyle,
            deepseekPanelStyle,
            enabledProviders = latest?.QuotaDashboard?.Providers.Select(value => value.Provider).ToArray(),
            quotaLayout = expandedQuotaStyle == "classic" ? latest?.QuotaDashboard?.Classic.Kind : latest?.QuotaDashboard?.Split.Kind,
            language = chinese ? "zh-Hans" : "en", appearance = islandAppearance, captureIncludesNativeBackdrop = !GlassVisible, position, displayMode,
            expanded, windowVisible = IsVisible, page, logicalWidth = viewport.Width, logicalHeight = viewport.Height,
            hostWidth = ActualWidth, hostHeight = ActualHeight, surfaceBounds, viewport,
            pixelWidth = image.PixelWidth, pixelHeight = image.PixelHeight, renderDpi = 96, windowDpi = dpi.PixelsPerInchX,
            nativeDpiFile = Path.GetFileName(nativePath),
            leadingWidth = HeaderLeading.DesiredSize.Width, trailingWidth = HeaderTrailing.DesiredSize.Width, quotaWidth = CompactQuotas(false).FirstOrDefault()?.Numbers.Width,
            target = destination, appliedFrame = lastFrame, embeddedFont = PacerFonts.Interface.Source,
            embeddedFontFace = resolvedFont?.FontUri.AbsoluteUri, embeddedFontWeight = resolvedFont?.Weight.ToOpenTypeWeight(),
            animations = AnimationsEnabled, quotaHeight = CompactQuotas(false).FirstOrDefault()?.Numbers.Height, quotaDesired = CompactQuotas(false).FirstOrDefault()?.Numbers.DesiredSize,
            renderingDiagnostics = new { frames = renderedFrames, meanMilliseconds = totalRenderMilliseconds / Math.Max(1, renderedFrames), worstMilliseconds = worstRenderMilliseconds, worstIntervalMilliseconds = worstFrameIntervalMilliseconds, boundsMilliseconds, visualsMilliseconds, layoutMilliseconds, renderTier = RenderCapability.Tier >> 16 },
            animationPhaseLocked = false, rows = rows.Skip(page * PageSize).Take(PageSize), header = latest?.Presentation?.Header
        }, new JsonSerializerOptions { WriteIndented = true, PropertyNamingPolicy = JsonNamingPolicy.CamelCase }));
    }
    internal async Task WaitForPresentationAsync()
    {
        var timeout = Stopwatch.StartNew();
        do
        {
            // Rendering a queued snapshot can request a compact projection and retarget the window.
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            await ShellProjection.WhenIdleAsync();
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            PresentationTestDisplay.Current?.ThrowIfFailed();
            if (Volatile.Read(ref queuedSnapshot) == null && !displayRefreshPending && !rendering && !renderCallback && taskbarMotion == null && !TaskbarPreparing &&
                (InTaskbarMode && !IsVisible || lastFrame.Finished && VisibleSizeMatches(destination.Width, destination.Height))) return;
            await Task.Delay(25);
        } while (timeout.Elapsed < TimeSpan.FromSeconds(20));
        throw new TimeoutException($"The synthetic window did not settle. Visible={IsVisible}, fullscreenSuppressed={FullscreenSuppressed}, {PresentationDiagnostics}");
    }
    internal bool VisibleSizeMatches(double width, double height)
    {
        return Math.Abs(Shell.ActualWidth - width) < 0.01 && Math.Abs(Shell.ActualHeight - height) < 0.01;
    }
    internal MotionBounds LogicalTarget => destination;
    internal bool IsExpandedForAutomation => expanded;
    internal void CollapseForAutomation() { SetPinned(false); SetExpanded(false); }
    private void RecordInteraction(string value)
    {
        if (interactionTrace.Count == 12) interactionTrace.Dequeue();
        interactionTrace.Enqueue($"{Clock():0.000} {value}");
    }
    internal void Reveal()
    {
        if (presentationStopped || updateInputSuspended) return;
        RecordInteraction("reveal");
        if (InTaskbarMode) { OpenTaskbarPanel(TaskbarLayout.PrimaryUid, ReadTaskbarAnchor()); return; }
        RequestIslandVisibility(); SetPinned(true); SetExpanded(true);
    }
    internal Task SynchronizeExpansionAsync() => Send("setExpanded", new { expanded });
    private string paintedAccent = "multicolor";
    internal void ApplyPreferences(DesktopPreferences preferences)
    {
        bool screenChanged = compactPreferences.DisplaySelection != preferences.DisplaySelection || compactPreferences.DisplayID != preferences.DisplayID
            || compactPreferences.DisplayName != preferences.DisplayName || compactPreferences.DisplayX != preferences.DisplayX || compactPreferences.DisplayY != preferences.DisplayY;
        // A previous display's save can finish after the pointer has moved again.
        bool arrival = FollowsPointer && !screenChanged && preferences.IslandPositionPerDisplay
            && preferences.IslandDisplayPlaces != compactPreferences.IslandDisplayPlaces;
        if (arrival && placeDisplay is { } shown && IslandScreenMemory.Load(preferences.IslandDisplayPlaces).TryGetValue(shown.Key, out var saved))
            preferences = IslandScreenMemory.Apply(preferences, saved.Place);
        bool placementChanged = compactPreferences.IslandPlacement != preferences.IslandPlacement ||
            compactPreferences.Position != preferences.Position || compactPreferences.DisplayMode != preferences.DisplayMode;
        if (screenChanged || placementChanged) { CancelMove(); ClearAlertHoverArea(); }
        bool memoryTurnedOn = preferences.IslandPositionPerDisplay && !compactPreferences.IslandPositionPerDisplay;
        bool expandModeChanged = compactPreferences.IslandExpandMode != preferences.IslandExpandMode;
        bool taskbarChanged = InTaskbarMode != preferences.TaskbarMode;
        bool hadAlert = ShowingAlert;
        if (screenChanged && preferences.DisplaySelection == "followPointer") pointerDisplay = SelectedDisplay.Display;
        if (preferences.HideProjects && !compactPreferences.HideProjects)
        {
            DismissAlert(layoutNow: false);
            ClearAlertViews();
            AutomationProperties.SetName(AlertAction, "");
        }
        compactPreferences = preferences;
        taskbarPreparedSize = null;
        if (taskbarChanged) SwitchTaskbarMode();
        if (!preferences.IslandAlertPopups) DismissAlert(layoutNow: false);
        if (FollowsPointer && (screenChanged || taskbarChanged || hadAlert && !ShowingAlert))
            screenChanged |= SelectPointerDisplay();
        if (expandModeChanged || placementChanged || screenChanged) CancelHiddenHover();
        UpdateCollapsedVisibility();
        if (expandModeChanged) { foregroundBeforeBarClick = null; UpdateMainAction(); }
        if (!InTaskbarMode && !arrival) RememberDisplayPlace(preferences, leavingTaskbar: taskbarChanged);
        // Light Liquid Glass turns the whole island light before its surface changes.
        bool toneChanged = PacerPalette.ApplyTone(preferences.IslandAppearance == "liquidGlassLight");
        PreferSurface(preferences.IslandAppearance);
        // A new accent repaints the services' colors in the quota views and rows.
        PacerPalette.ApplyAccent(preferences.AccentColor);
        bool accentChanged = paintedAccent != PacerPalette.Accent; paintedAccent = PacerPalette.Accent;
        position = preferences.PositionIndex;
        displayMode = Array.IndexOf(new[] { "automatic", "notch", "floating" }, preferences.DisplayMode);
        showAppButtons = preferences.ShowAppButtons;
        if (accentChanged || toneChanged) InvalidatePanel(rebuildRows: true);
        if (toneChanged) RepaintTone();
        if ((toneChanged || accentChanged) && alert != null) ShowAlertContent(alert, replacing: false);
        // The style draws from both of Core's layouts, so it needs no new snapshot.
        if (expandedQuotaStyle != preferences.ExpandedQuotaStyle || deepseekPanelStyle != preferences.DeepSeekPanelStyle)
        {
            expandedQuotaStyle = preferences.ExpandedQuotaStyle;
            deepseekPanelStyle = preferences.DeepSeekPanelStyle;
            InvalidatePanel(rebuildRows: false);
        }
        UpdateAppButtons(); UpdateCompactBar(); ApplyHeaderActions();
        if (!MoreButton.ContextMenu.IsOpen) BuildMoreMenu();
        // Turning the memory on records the current display's place.
        if (!taskbarChanged && (screenChanged || memoryTurnedOn) && PresentationSource.FromVisual(this) != null && screenGeometry == null) QueueDisplayRefresh(force: true);
        else Relayout(snap: placementChanged || taskbarChanged || screenChanged);
        if (taskbarChanged && !InTaskbarMode) QueueDisplayRefresh(force: true);
        ApplyFullscreenVisibility(); occlusion?.Request();
    }
    private void UpdateAppButtons()
    {
        string availability = showAppButtons + ":" + string.Join(",", latest?.Modules?.Select(value => $"{value.Provider}:{value.Enabled}:{value.Installed}")
            ?? latest?.Sources.Select(value => value.Provider) ?? []);
        if (availability == appAvailabilitySignature && Clock() < nextAppAvailabilityScan) return;
        appAvailabilitySignature = availability; nextAppAvailabilityScan = Clock() + 60;
        var enabled = latest?.Modules?.Where(value => value.Enabled).Select(value => value.Provider).ToHashSet()
            ?? latest?.Sources.Select(value => value.Provider).ToHashSet() ?? [];
        var available = desktopApplications?.Available() ?? [];
        bool canOpenHarness = available.Any(value => value.Provider == "deepseek");
        if (harnessAvailable != canOpenHarness) { harnessAvailable = canOpenHarness; foreach (var row in TaskRowsIn(TaskPages)) BindTaskAction(row); }
        var local = latest?.Modules?.Where(value => value is { Installed: true, Enabled: true, DisplayName: not null }
            && WindowsConversationApplication.CanOpenApplication(value.Provider)).Select(value => value.Provider) ?? [];
        availableApplications = available.Where(value => enabled.Contains(value.Provider)).Select(value => value.Provider).Concat(local).ToArray();
        string[] apps = showAppButtons ? availableApplications : [];
        string signature = string.Join(",", apps);
        if (signature == appButtonsSignature) return;
        appButtonsSignature = signature; AppButtons.Children.Clear();
        foreach (string provider in apps)
        {
            var button = new Button { Style = (Style)FindResource("IconButton") };
            string symbol = DesktopPreferences.IsLegacyProvider(provider) ? GuideArt.ProviderSymbol(provider)
                : GuideArt.Symbol(latest?.Modules?.FirstOrDefault(module => module.Provider == provider)?.Symbol ?? "circle.circle");
            button.Content = ProviderIcon.CreateLaunch(provider, 17, button, symbol);
            SetButtonName(button, OpenApplicationLabel(provider));
            AutomationProperties.SetAutomationId(button, "island.open." + provider);
            button.Click += async (_, _) =>
            {
                if (presentationStopped || !expanded || !Expanded.IsAccessible || !AppButtons.Children.Contains(button)) return;
                await OpenDesktopApplicationAsync(provider);
            };
            AppButtons.Children.Add(button);
        }
        AppButtons.Visibility = AppButtonsDivider.Visibility = apps.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
    }
    private string OpenApplicationLabel(string provider) => DesktopPreferences.IsLegacyProvider(provider) ? ui.Text("windows.open." + provider)
        : ui.Text("activity.open_app").Replace("%@", latest?.Modules?.FirstOrDefault(module => module.Provider == provider)?.DisplayName ?? provider, StringComparison.Ordinal);
    /// Enabled modules whose desktop app is installed, whether or not their buttons show.
    private string[] availableApplications = [];
    private IEnumerable<string> AvailableApplications() => availableApplications;
    /// An app the header leaves out opens from the More menu.
    private async Task OpenDesktopApplicationFromMenu(string provider)
    {
        if (presentationStopped || !expanded || showAppButtons || !availableApplications.Contains(provider)) return;
        await OpenDesktopApplicationAsync(provider);
    }
    private async Task OpenDesktopApplicationAsync(string provider)
    {
        ClearNavigationError();
        bool opened = DesktopPreferences.IsLegacyProvider(provider) ? desktopApplications?.Open(provider) == true
            : !demo && await WindowsConversationApplication.OpenApplicationAsync(provider);
        if (presentationStopped || !expanded) return;
        if (opened) DismissForSettings();
        else ShowNavigationError(ui.Text("windows.app.open_failed"));
    }
    private void OnMouseEnter(object sender, MouseEventArgs e)
    {
        if (move != null || presentationStopped || updateInputSuspended) return;
        if (ShowingAlert) { if (sender == Shell) TrackAlertPointer(true); return; }
        if (InTaskbarMode) return;
        if (alertView != null && !expanded) return;
        RecordInteraction("hover-in"); collapse.Stop();
        if (expanded || compactPreferences.IslandExpandMode != "hover" || hiddenDwell.IsEnabled) return;
        if (!ShowsHiddenIsland) { SetExpanded(true); return; }
        hiddenHoverFeedback = true; hiddenDwell.Start(); Relayout();
    }
    private void OnMouseLeave(object sender, MouseEventArgs e)
    {
        if (move != null || presentationStopped) return;
        if (ShowingAlert) { if (sender == Shell) TrackAlertPointer(false); return; }
        if (InTaskbarMode) return;
        RecordInteraction("hover-out");
        if (CancelHiddenHover()) Relayout();
        if (expanded && !pinned && !MoreButton.ContextMenu.IsOpen) collapse.Start();
    }
    private void OnPin(object sender, RoutedEventArgs e) => SetPinned(!pinned);
    private void BarClicked()
    {
        if (InTaskbarMode || ShowingAlert) return;
        if (compactPreferences.IslandExpandMode == "click")
        {
            if (expanded) { CloseAndReturnFocus(); return; }
            SetPinned(true); SetExpanded(true);
            // Activation lets Esc and a click elsewhere close the panel. Focus goes to the window, not the
            // bar, so a pointer click draws no focus ring; a keyboard press keeps the focus it already has.
            if (pinned && PresentationTestDisplay.Current == null)
            {
                foregroundBeforeBarClick = GetForegroundWindow();
                Activate(); if (!IsKeyboardFocusWithin) Focus();
            }
        }
        else { SetPinned(!pinned); SetExpanded(true); }
    }
    private void CloseAndReturnFocus()
    {
        var target = foregroundBeforeBarClick.GetValueOrDefault();
        SetPinned(false); SetExpanded(false);
        if (target == IntPtr.Zero) return;
        var island = new WindowInteropHelper(this).Handle;
        if (island != IntPtr.Zero && target != island && IsWindow(target) && GetForegroundWindow() == island)
            SetForegroundWindow(target);
    }
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool IsWindow(IntPtr hwnd);
    [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool SetForegroundWindow(IntPtr hwnd);
    private void SetPinned(bool value)
    {
        value = value && !updateInputSuspended;
        if (value) ClearAlertHoverArea();
        pinned = value;
        foregroundBeforeBarClick = null;
        PinButton.Background = value ? PacerPalette.Hover : Brushes.Transparent;
        PinButton.Foreground = value ? PacerPalette.Primary : PacerPalette.Secondary;
        ((IconGlyph)PinButton.Content).Symbol = value ? "pin.fill" : "pin";
        SetButtonName(PinButton, ui.Text(value ? "common.unpin" : "common.pin"));
        if (compactPreferences.IslandExpandMode == "hover") UpdateMainAction();
    }
    internal bool CanMarkAllRead { get; private set; }
    internal Task MarkAllReadAsync() => latest is { } snapshot ? Send("markAllRead", new { snapshotSequence = snapshot.Sequence }) : Task.CompletedTask;
    internal Task RefreshAsync() => Send("refresh", new { discover = true });
    private async void OnMarkRead(object sender, RoutedEventArgs e) => await MarkAllReadAsync();
    private async void OnRefresh(object sender, RoutedEventArgs e) => await RefreshAsync();
    private void OnQuit(object sender, RoutedEventArgs e) => QuitRequested?.Invoke();
    private void OnSettings(object sender, RoutedEventArgs e)
    { DismissForSettings(); SettingsRequested?.Invoke(); }
    /// Return to Top Center from the panel: the same change as Settings' button,
    /// so each display's remembered place follows it too.
    private async void OnRecenter(object sender, RoutedEventArgs e)
    {
        if (presentationStopped || updateInputSuspended || !expanded || move != null || displayedPlacement != null
            || !RecenterButton.IsVisible || !RecenterButton.IsEnabled || SaveIslandPlacement is not { } save) return;
        RecordInteraction("recenter");
        PreferencesApplyResult result;
        try { result = await save(previous => previous with { IslandPlacement = null, Position = "center", PositionChosen = false, DisplayMode = "floating" }); }
        catch (Exception error) when (error is not OutOfMemoryException) { result = PreferencesApplyResult.EngineFailed; }
        if (presentationStopped || result == PreferencesApplyResult.Applied) return;
        SetStatus(ui.Text(result == PreferencesApplyResult.SaveFailed ? "windows.settings.save_failed" : "windows.settings.apply_failed"));
    }
    internal void DismissForSettings()
    { CancelMove(); MoreButton.ContextMenu.IsOpen = false; SetPinned(false); SetExpanded(false); }
    private void OnMore(object sender, RoutedEventArgs e)
    {
        collapse.Stop(); BuildMoreMenu(); MoreButton.ContextMenu.PlacementTarget = MoreButton; MoreButton.ContextMenu.IsOpen = true;
    }
    private void OnKeyDown(object sender, KeyEventArgs e)
    {
        if (InTaskbarMode && !TaskbarPanelOpen) return;
        if (e.Key == Key.Escape) { RecordInteraction("escape"); CloseAndReturnFocus(); e.Handled = true; }
        if (IsPagingInput(e.Key, e.SystemKey, Keyboard.Modifiers, IsEditing(e.OriginalSource as DependencyObject)))
        { Key key = e.Key == Key.System ? e.SystemKey : e.Key; ChangePage(key == Key.Left ? -1 : 1); e.Handled = true; }
        if (demo && (Keyboard.Modifiers & ModifierKeys.Control) != 0 && e.Key >= Key.D1 && e.Key <= Key.D5)
            _ = Send("demoStage", new { demoStage = (int)e.Key - (int)Key.D1 });
    }
    private void OnPreviousPage(object sender, RoutedEventArgs e) => ChangePage(-1);
    private void OnNextPage(object sender, RoutedEventArgs e) => ChangePage(1);
    private void OnTaskWheel(object sender, MouseWheelEventArgs e)
    {
        if ((Keyboard.Modifiers & ModifierKeys.Shift) == 0) return;
        ChangePage(e.Delta < 0 ? 1 : -1); e.Handled = true;
    }
    private void OnTaskPointerDown(object sender, MouseButtonEventArgs e) => pointerDown = e.GetPosition(TaskPages);
    private void OnTaskPointerUp(object sender, MouseButtonEventArgs e)
    {
        if (pointerDown is Point start)
        {
            Vector movement = e.GetPosition(TaskPages) - start;
            if (Math.Abs(movement.X) > Math.Max(40, Math.Abs(movement.Y) * 1.5)) ChangePage(movement.X < 0 ? 1 : -1);
        }
        pointerDown = null;
    }
    private void OnClosing(object? sender, CancelEventArgs e)
    {
        if (AllowClose) { StopPresentation(); return; }
        e.Cancel = true;
        if (InTaskbarMode) { DismissForSettings(); DismissAlert(); }
        else { visibleRequested = false; ApplyFullscreenVisibility(); }
    }
    private void SetExpanded(bool value, bool snap = false)
    {
        if (value && (updateInputSuspended || move?.Active == true || InTaskbarMode && taskbarPanelAnchor == null)) return;
        collapse.Stop();
        bool feedback = CancelHiddenHover();
        if (value == expanded) { if (feedback) Relayout(); return; }
        if (!value) { ClearAlertHoverArea(); Keyboard.ClearFocus(); }
        if (value) DismissAlert(layoutNow: false);
        if (!value && pageBeforeAlert is { } previousPage)
        {
            scrollToAlertTask = null; pageBeforeAlert = null;
            page = Math.Clamp(previousPage, 0, PageCount - 1); panelDirty = true;
            ExpandedScroll.ScrollToVerticalOffset(scrollBeforeAlert);
        }
        expanded = value;
        if (!value && InTaskbarMode) taskbarPanelAnchor = null;
        if (compactPreferences.IslandExpandMode == "click") UpdateMainAction();
        // A collapsed island skipped the panel's snapshots; it is built once, before it is measured.
        // Rows kept from a hidden panel resume their loops once they show.
        if (value) { RefreshDirtyPanel(); if (!InTaskbarMode) RefreshRowMotion(); }
        PaceBadges();
        UIElementAutomationPeer.FromElement(this)?.RaisePropertyChangedEvent(ExpandCollapsePatternIdentifiers.ExpandCollapseStateProperty,
            value ? ExpandCollapseState.Collapsed : ExpandCollapseState.Expanded,
            value ? ExpandCollapseState.Expanded : ExpandCollapseState.Collapsed);
        Relayout(snap); _ = Send("setExpanded", new { expanded = value });
        if (!value) FollowPointer();
    }
    private (MotionBounds Screen, MotionBounds Work) LayoutBounds(TaskbarAnchor? taskbarAnchor = null)
    {
        if (InTaskbarMode && (taskbarAnchor ?? ActiveTaskbarAnchor) is { } anchor)
        {
            MotionBounds Logical(ScreenRectangle r) => new(r.Left / anchor.Scale, r.Top / anchor.Scale,
                (r.Right - r.Left) / anchor.Scale, (r.Bottom - r.Top) / anchor.Scale);
            return (Logical(anchor.Monitor), Logical(anchor.WorkArea));
        }
        if (screenGeometry != null) return screenGeometry();
        var current = IslandScreen.Read(this, SelectedDisplay.Display);
        return (current.Screen, current.Work);
    }
    private IslandLayout MeasureLayout((MotionBounds Screen, MotionBounds Work) bounds, double contentWidth, double contentHeight,
        double headerWidth, bool open, (bool OpensUp, double Y)? anchor = null)
    {
        if (InTaskbarMode)
            return geometry.Measure(bounds.Screen, bounds.Work, 2, 0, 0, 0, open, contentWidth, contentHeight, 0, 0);
        var preferences = displayedPlacement ?? compactPreferences;
        if (preferences.DisplayMode != "notch" && preferences.IslandPlacement is { } placement)
            return MeasurePlacement(placement, bounds.Screen, bounds.Work, contentWidth, contentHeight, headerWidth, open, anchor);
        return geometry.Measure(bounds.Screen, bounds.Work, displayMode, 0, 0, position, open, contentWidth, contentHeight, headerWidth, measuredStripHeight, CompactSizeIndex);
    }
    private IslandLayout MeasurePlacement(IslandPlacement placement, MotionBounds screen, MotionBounds work,
        double contentWidth, double contentHeight, double headerWidth, bool open, (bool OpensUp, double Y)? anchor = null)
    {
        int side = placement.Edge == IslandEdge.Left ? 1 : placement.Edge == IslandEdge.Right ? 3 : 0;
        var measured = geometry.Measure(screen, work, 2, 0, 0, side, false, contentWidth, contentHeight, headerWidth, measuredStripHeight, CompactSizeIndex);
        return placement.Arrange(work, measured, measured.Target.Width, measured.Target.Height, contentHeight, open, anchor);
    }
    private void Relayout(bool snap = false, (double Header, double Strip)? compactSize = null, TaskbarAnchor? prepareTaskbar = null)
    {
        if (move?.Active == true && !snap) return;
        TaskbarAnchor? panelAnchor = null;
        if (InTaskbarMode)
        {
            if ((prepareTaskbar ?? ActiveTaskbarAnchor) is not { } anchor)
            {
                if (!TaskbarPreparing) CloseTaskbarFace();
                return;
            }
            if (ShowingAlert) { LayoutTaskbarFace(anchor, motion.AlertWidth, AlertHeight); return; }
            if (prepareTaskbar == null && taskbarPreparedSize is { } prepared)
            {
                taskbarPreparedSize = null;
                if ((prepared.Anchor with { Icon = anchor.Icon }) == anchor)
                {
                    LayoutTaskbarFace(anchor, prepared.Width, prepared.Height);
                    return;
                }
            }
            panelAnchor = anchor;
        }
        var bounds = LayoutBounds(panelAnchor);
        if (FollowsPointer && currentDisplay is { } previous && previous.Screen != bounds.Screen) snap = true;
        if (alertHoverBounds != null && bounds.Work != alertWorkArea) ClearAlertHoverArea();
        // Never reuse a constrained lane's measured size as its natural width.
        var size = compactSize ?? (InTaskbarMode ? (Header: 0.0, Strip: 0.0) : MeasureCompactBar());
        laidOutCompactSize = size;
        double measuredHeader = size.Header;
        dragHeaderWidth = measuredHeader;
        double rowsHeight = RowsHeight(rows.Count);
        double contentWidth, contentHeight;
        // A collapsed island keeps the panel's last measured size: its
        // snapshots wait for the next opening, which measures it again.
        if (panelAnchor == null && !expanded && latest != null && panelSize is { } kept)
            (contentWidth, contentHeight) = kept;
        else
        {
            // Every section header must fit, the one carrying the buttons above all.
            double headerWidth = 0;
            foreach (var header in sectionHeaders.Count > 0 ? sectionHeaders : [TaskToolbar])
            { header.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity)); headerWidth = Math.Max(headerWidth, header.DesiredSize.Width); }
            contentWidth = Math.Max((tasksShown ? measuredRowsWidth : 0) + 12, headerWidth + 12);
            var widthProbe = MeasureLayout(bounds, contentWidth, 0, measuredHeader, expanded || panelAnchor != null);
            double availableContentWidth = Math.Max(1, widthProbe.CanvasWidth - 12 - (widthProbe.Position != 0 ? widthProbe.StripWidth : 0));
            if (panelAnchor is { } trayAnchor)
            {
                double width = taskbarCanvas is { Face: MotionRest.Panel } canvas && canvas.Anchor == trayAnchor ? canvas.Width : widthProbe.CanvasWidth;
                availableContentWidth = Math.Max(1, trayAnchor.Frame(width, 1).Width / trayAnchor.Scale - 12);
            }
            // Before the first snapshot the panel reserves the original quota row.
            if (latest == null)
            {
                contentHeight = 4 + 24 + 4 + rowsHeight + 21 + 24 + 8 + 133 + 4 + 14;
                if (StatusLabel.Visibility == Visibility.Visible) { StatusLabel.Measure(new Size(availableContentWidth, double.PositiveInfinity)); contentHeight += StatusLabel.DesiredSize.Height; }
            }
            else
            {
                InvalidatePanelMeasure();
                PanelContent.Measure(new Size(availableContentWidth, double.PositiveInfinity));
                contentHeight = PanelContent.DesiredSize.Height;
                PanelMeasures++;
            }
            // IslandModel.updateMeasuredContentHeight also rounds upward. A
            // fractional text line must not create a scrollbar and narrow the
            // already measured content when geometry snaps the panel to points.
            contentHeight = Math.Ceiling(contentHeight);
            if (latest != null && prepareTaskbar == null) panelSize = (contentWidth, contentHeight);
            if (panelAnchor is { } taskbarAnchor)
            {
                if (prepareTaskbar != null) taskbarPreparedSize = (taskbarAnchor, widthProbe.CanvasWidth, contentHeight);
                LayoutTaskbarFace(taskbarAnchor, widthProbe.CanvasWidth, contentHeight);
                return;
            }
        }
        int previousAnchor = layout.MotionAnchor;
        layout = MeasureLayout(bounds, contentWidth, contentHeight, measuredHeader, expanded, snap ? null : expansionAnchor);
        // If the panel had to move to fit, hold that edge until it closes.
        if (expanded)
            expansionAnchor = (layout.OpensUp, layout.Target.Y + (layout.OpensUp ? layout.Target.Height : 0));
        canHideCollapsed = geometry.CanHide(layout.HiddenEdge);
        if (!canHideCollapsed) CancelHiddenHover();
        MotionRest rest = expanded ? MotionRest.Panel : ShowingAlert ? MotionRest.Alert : ShowsHiddenIsland
            ? hiddenHoverFeedback ? MotionRest.HiddenHover : MotionRest.Hidden : MotionRest.Bar;
        int motionAnchor = layout.MotionAnchor;
        bool hidden = rest is MotionRest.Hidden or MotionRest.HiddenHover;
        snap |= previousAnchor != layout.MotionAnchor && !lastFrame.Alert.HasAlert && !ShowingAlert && !hidden && lastFrame.Hidden == 0;
        var target = hidden ? geometry.HiddenFrame(layout.Target, layout.HiddenEdge, hiddenHoverFeedback) ?? layout.Target : layout.Target;
        if (rest == MotionRest.Alert)
        {
            alertWorkArea = bounds.Work;
            alertPlacement = geometry.PlaceAlert(bounds.Screen, bounds.Work, layout.Attached, layout.Target, layout.Dock,
                layout.MotionAnchor, motion.AlertWidth, AlertHeight);
            target = alertPlacement.Frame;
            motionAnchor = alertPlacement.Anchor;
        }
        ApplyPresentationLayout();
        var buttonVisibility = hidden ? Visibility.Visible : Visibility.Collapsed;
        Header.IsHitTestVisible = Header.IsEnabled = !hidden && !ShowingAlert;
        Strip.IsHitTestVisible = Strip.IsEnabled = !hidden && !ShowingAlert;
        if (HiddenAction.Visibility != buttonVisibility)
        {
            HiddenAction.Visibility = buttonVisibility;
            UIElementAutomationPeer.FromElement(this)?.ResetChildrenCache();
        }
        bool blackHeader = !hidden && !ShowingAlert && layout.Attached && islandAppearance == "liquidGlass";
        if (snap)
        {
            StopRendering(); motion.Dispose();
            destination = target; destinationRest = rest; destinationBlackHeader = blackHeader; DestinationAnchor = motionAnchor;
            reducedHandleTransition = false;
            motionRevision++; transitionStarted = Clock();
            motion = new NativeMotion(Path.Combine(AppContext.BaseDirectory, "Engine"), destination, rest, blackHeader, motionAnchor);
            var frame = motion.At(transitionStarted);
            surfaceBounds = hidden ? frame.Window : destination;
            if (alertHoverBounds is { } hover) surfaceBounds = Union(surfaceBounds, hover);
            NativeWindowBounds.Apply(this, surfaceBounds); ApplyMotion(frame);
            return;
        }
        bool reduce = !AnimationsEnabled && (ShowingAlert || lastFrame.Alert.HasAlert || hidden || lastFrame.Hidden > 0 || reducedHandleTransition && !lastFrame.Finished && lastFrame.Header < 1);
        if (target == destination && destinationRest == rest && destinationBlackHeader == blackHeader && DestinationAnchor == motionAnchor
            && (!rendering || reducedHandleTransition == reduce)) return;
        reducedHandleTransition = reduce;
        destination = target;
        destinationRest = rest;
        DestinationAnchor = motionAnchor;
        destinationBlackHeader = blackHeader;
        motionRevision++;
        Expanded.Visibility = Visibility.Visible;
        transitionStarted = Clock(); motion.RetargetTo(destination, rest, transitionStarted, blackHeader, motionAnchor, reducedHandleTransition);
        if (!AnimationsEnabled && !reducedHandleTransition)
        {
            // Nothing is displayed between here and the settled frame, so the
            // surface goes straight to its settled outline without growing first.
            StopRendering(); var settled = motion.SettledAt(transitionStarted);
            FitSurface(settled); ApplyMotion(settled);
            return;
        }
        PrepareSurface();
        // Allocation can wait on the system compositor. Start the displayed
        // transition after that work, retaining the same last displayed sample.
        transitionStarted = Clock(); motion.RetargetTo(destination, rest, transitionStarted, blackHeader, motionAnchor, reducedHandleTransition);
        if (reducedHandleTransition) ApplyMotion(motion.At(transitionStarted));
        StartRendering();
    }
    private void PrepareSurface()
    {
        surfaceBounds = Union(surfaceBounds, motion.CanvasAt(transitionStarted));
        if (PresentationTestDisplay.Current is { } display) surfaceBounds = display.ClipCanvas(surfaceBounds);
        NativeWindowBounds.Apply(this, surfaceBounds);
        PlaceShell(lastFrame.Window.Width > 0 ? lastFrame.Drawing : layout.Target);
    }
    private static MotionBounds Union(MotionBounds a, MotionBounds b)
    {
        var union = Rect.Union(new Rect(a.X, a.Y, a.Width, a.Height), new Rect(b.X, b.Y, b.Width, b.Height));
        return new(union.X, union.Y, union.Width, union.Height);
    }
    /// A finished transition trims the canvas grown for the spring. It is
    /// transparent, but a layered window still pushes all of it on every later
    /// frame of the bar's own motion. Ordinary bar and panel transitions trim
    /// only the right and bottom edges. Moving to a
    /// new origin would show each layered window's previous bitmap at the new
    /// place until WPF draws again, so the shell, its glass and its shoulders
    /// or shadow would jump apart for a frame or two. A kept origin shows the
    /// same pixels, and the next transition grows the far edges back in place.
    private void FitSurface(MotionFrame frame)
    {
        var settled = destination;
        var drawing = frame.Alert.HasAlert ? frame.Drawing : frame.Window;
        if (drawing.Width > 0 && drawing.Height > 0) settled = Union(settled, drawing);
        if (alertHoverBounds is { } hover) settled = Union(settled, hover);
        // A bottom-corner strip can extend above its shorter alert. Trim the
        // spring canvas at both ends when the alert lands or finishes folding.
        var fitted = alertView != null ? settled : FittedSurface(surfaceBounds, settled);
        if (PresentationTestDisplay.Current is { } display) fitted = display.ClipCanvas(fitted);
        if (fitted == surfaceBounds) return;
        surfaceBounds = fitted;
        NativeWindowBounds.Apply(this, surfaceBounds);
    }
    /// The settled outline with the current origin, unless the outline starts
    /// above or left of it (only a transition without motion does that).
    internal static MotionBounds FittedSurface(MotionBounds current, MotionBounds settled)
    {
        double x = Math.Min(current.X, settled.X), y = Math.Min(current.Y, settled.Y);
        return new(x, y, settled.X + settled.Width - x, settled.Y + settled.Height - y);
    }
    /// The settled window surface, in logical points; read by the presentation checks.
    internal MotionBounds SurfaceBounds => surfaceBounds;
    private void PlaceShell(MotionBounds frame)
    {
        Shell.Width = frame.Width; Shell.Height = frame.Height;
        // Compensate for the whole-pixel native origin while retaining the
        // original logical geometry within the transparent drawing surface.
        if (InTaskbarMode) OffsetTaskbarFace(frame);
        else { ShellOffset.X = frame.X - Left; ShellOffset.Y = frame.Y - Top; }
        if (alertHoverBounds is { } hover)
        { AlertHoverOffset.X = hover.X - Left; AlertHoverOffset.Y = hover.Y - Top; }
    }
    private void ApplyPresentationLayout()
    {
        int effective = layout.Position;
        bool side = effective != 0, left = effective is 1 or 2;
        Header.Height = layout.HeaderHeight;
        Header.VerticalAlignment = HeaderBand.VerticalAlignment = layout.OpensUp ? VerticalAlignment.Bottom : VerticalAlignment.Top;
        Header.Visibility = side || ShowsHiddenIsland && lastFrame.Header == 0 ? Visibility.Collapsed : Visibility.Visible;
        UpdateStripVisibility(lastFrame);
        Strip.HorizontalAlignment = left ? HorizontalAlignment.Left : HorizontalAlignment.Right;
        Strip.Width = layout.StripWidth;
        Expanded.Width = Math.Max(1, layout.CanvasWidth - 12 - (side ? layout.StripWidth : 0));
        Expanded.Height = Math.Max(1, layout.CanvasHeight - (side ? 0 : layout.HeaderHeight));
        Expanded.HorizontalAlignment = side ? left ? HorizontalAlignment.Left : HorizontalAlignment.Right : HorizontalAlignment.Center;
        // Content opening upward stays next to the header while the shell grows away from it.
        Expanded.VerticalAlignment = effective is 2 or 4 || (!side && layout.OpensUp) ? VerticalAlignment.Bottom : VerticalAlignment.Top;
        Expanded.Margin = side ? new Thickness(left ? layout.StripWidth + 6 : 6, 0, left ? 6 : layout.StripWidth + 6, 0)
            : layout.OpensUp ? new Thickness(6, 0, 6, layout.HeaderHeight) : new Thickness(6, layout.HeaderHeight, 6, 0);
    }
    private void UpdateStripVisibility(MotionFrame frame)
    {
        Strip.Visibility = InTaskbarMode || layout.Position == 0 ? Visibility.Collapsed :
            ShowsHiddenIsland && frame.Hidden == 1 && frame.Header == 0 ? Visibility.Hidden : Visibility.Visible;
    }
    private double Clock() => presentationClock?.Invoke() ?? (double)Stopwatch.GetTimestamp() / Stopwatch.Frequency;
    private void StartRendering()
    {
        if (InTaskbarMode) return;
        if (presentationStopped || rendering || !IsVisible) return;
        rendering = true; CompositionTarget.Rendering += OnRenderFrame;
    }
    private void StopRendering() { if (!rendering) return; rendering = false; CompositionTarget.Rendering -= OnRenderFrame; }
    private void OnRenderFrame(object? sender, EventArgs e)
    {
        // Resizing a layered HWND can pump the dispatcher and re-enter this
        // callback. Finish the displayed sample before taking another one.
        if (renderCallback || !rendering) return;
        renderCallback = true;
        double callbackStarted = Clock();
        try
        {
            int revision = motionRevision;
            if (lastRenderedAt >= transitionStarted && lastRenderedAt > 0) worstFrameIntervalMilliseconds = Math.Max(worstFrameIntervalMilliseconds, (callbackStarted - lastRenderedAt) * 1000);
            renderedFrames++; lastRenderedAt = Clock();
            MotionFrame frame = AnimationsEnabled || reducedHandleTransition ? motion.At(Clock()) : motion.SettledAt(Math.Max(Clock(), transitionStarted));
            if (frame.Finished && revision == motionRevision)
            {
                // Shrink before the last frame is applied, so the shell and its
                // decoration are placed in the final surface once.
                FitSurface(frame);
                if (revision != motionRevision) return;
            }
            ApplyMotion(frame);
            if (frame.Finished && revision == motionRevision) StopRendering();
        }
        finally
        {
            double duration = (Clock() - callbackStarted) * 1000;
            totalRenderMilliseconds += duration; worstRenderMilliseconds = Math.Max(worstRenderMilliseconds, duration);
            renderCallback = false;
        }
    }
    private void ApplyMotion(MotionFrame frame)
    {
        bool preparingTaskbar = TaskbarPreparing;
        // The spring can overshoot a clamped target or reverse before it lands.
        // Keep the moving face in the work area through its return to a Free Move bar.
        if (!InTaskbarMode && frame.Alert.HasAlert && (destinationRest == MotionRest.Alert || !layout.Attached))
            frame = frame with { Bounds = IslandPlacementGeometry.Clamp(alertWorkArea, frame.Bounds) };
        bool taskbarTintChanged = InTaskbarMode && GlassVisible
            && (frame.Alert.HasAlert != lastFrame.Alert.HasAlert || frame.Alert.Shape != lastFrame.Alert.Shape);
        lastFrame = frame;
        if (frame.Finished && !expanded) expansionAnchor = null;
        double started = Clock();
        var drawing = frame.Drawing;
        PlaceShell(drawing);
        boundsMilliseconds += (Clock() - started) * 1000; started = Clock();
        // The collapsed corners grow to the expanded panel's 27 as it opens.
        double collapsed = CollapsedRadius(), radius = collapsed + (27 - collapsed) * frame.Expansion;
        int effective = InTaskbarMode ? 0 : layout.Position;
        Shell.CornerRadius = InTaskbarMode ? new(27) : effective is 1 or 2 ? new(0, radius, radius, 0) : effective is 3 or 4 ? new(radius, 0, 0, radius)
            : layout.Attached || layout.Dock == IslandEdge.Top ? new(0, 0, radius, radius)
            : layout.Dock == IslandEdge.Bottom ? new(radius, radius, 0, 0) : new(radius);
        if (frame.Hidden > 0 || frame.Feedback > 0)
            Shell.CornerRadius = HiddenCorners(Shell.CornerRadius, collapsed, frame);
        if (frame.Alert.HasAlert)
        {
            double shape = frame.Alert.Shape, alertRadius = motion.AlertRadius(frame.Bounds.Height);
            var c = Shell.CornerRadius;
            double Blend(double start, FlatSides adjacent) =>
                start + (((alertPlacement.Flat & adjacent) == 0 ? alertRadius : 0) - start) * shape;
            Shell.CornerRadius = new(Blend(c.TopLeft, FlatSides.Top | FlatSides.Left), Blend(c.TopRight, FlatSides.Top | FlatSides.Right),
                Blend(c.BottomRight, FlatSides.Bottom | FlatSides.Right), Blend(c.BottomLeft, FlatSides.Bottom | FlatSides.Left));
        }
        Shell.Clip = ClipShape(drawing.Width, drawing.Height, Shell.CornerRadius);
        if (InTaskbarMode) taskbarContour = null;
        UpdateRim(drawing.Width, drawing.Height, Shell.CornerRadius);
        UpdateDecoration(frame);
        PaintHandle(frame);
        Header.Opacity = Strip.Opacity = frame.Header;
        UpdateStripVisibility(frame);
        Strip.MaxHeight = frame.Alert.HasAlert || frame.Hidden > 0 ? drawing.Height : double.PositiveInfinity;
        Strip.MaxWidth = frame.Hidden > 0 ? drawing.Width : double.PositiveInfinity;
        Header.Effect = Strip.Effect = frame.Alert.HeaderBlur > 0 ? new System.Windows.Media.Effects.BlurEffect { Radius = frame.Alert.HeaderBlur } : null;
        if (!preparingTaskbar) ApplyAlertFrame(frame);
        Header.Visibility = !InTaskbarMode && effective == 0 && (frame.Header > 0 || !ShowsHiddenIsland) ? Visibility.Visible : Visibility.Collapsed;
        Expanded.Opacity = frame.Content;
        RevealOffset.X = effective == 0 ? 0 : (effective is 1 or 2 ? 1 : -1) * (1 - frame.Content) * 8;
        RevealOffset.Y = effective == 0 ? (layout.OpensUp ? -1 : 1) * (1 - frame.Content) * 8 : 0;
        bool interactive = expanded && frame.Content > 0.95;
        Expanded.IsHitTestVisible = interactive; Expanded.SetAccessible(interactive);
        KeyboardNavigation.SetTabNavigation(Expanded, interactive ? KeyboardNavigationMode.Continue : KeyboardNavigationMode.None);
        Expanded.Visibility = expanded || frame.Content > 0 ? Visibility.Visible : Visibility.Collapsed;
        visualsMilliseconds += (Clock() - started) * 1000; started = Clock();
        ((FrameworkElement)Content).UpdateLayout();
        if (!preparingTaskbar) UIElementAutomationPeer.FromElement(this)?.InvalidatePeer();
        layoutMilliseconds += (Clock() - started) * 1000;
        if (preparingTaskbar) return;
        if (taskbarTintChanged) RefreshSurface();
        SyncBackdrop();
        if (interactive) ScrollToAlertRow();
        FrameApplied?.Invoke(frame);
    }
    internal static Geometry ClipShape(double width, double height, CornerRadius corners)
    {
        var path = new StreamGeometry();
        using (var geometry = path.Open())
        {
            geometry.BeginFigure(new Point(corners.TopLeft, 0), true, true);
            geometry.LineTo(new Point(width - corners.TopRight, 0), true, false);
            if (corners.TopRight > 0) geometry.ArcTo(new Point(width, corners.TopRight), new Size(corners.TopRight, corners.TopRight), 0, false, SweepDirection.Clockwise, true, false);
            geometry.LineTo(new Point(width, height - corners.BottomRight), true, false);
            if (corners.BottomRight > 0) geometry.ArcTo(new Point(width - corners.BottomRight, height), new Size(corners.BottomRight, corners.BottomRight), 0, false, SweepDirection.Clockwise, true, false);
            geometry.LineTo(new Point(corners.BottomLeft, height), true, false);
            if (corners.BottomLeft > 0) geometry.ArcTo(new Point(0, height - corners.BottomLeft), new Size(corners.BottomLeft, corners.BottomLeft), 0, false, SweepDirection.Clockwise, true, false);
            geometry.LineTo(new Point(0, corners.TopLeft), true, false);
            if (corners.TopLeft > 0) geometry.ArcTo(new Point(corners.TopLeft, 0), new Size(corners.TopLeft, corners.TopLeft), 0, false, SweepDirection.Clockwise, true, false);
        }
        path.Freeze(); return path;
    }
    internal void StopPresentation()
    {
        if (harnessAccounts != null) harnessAccounts.Changed -= UpdateHarnessAccount;
        if (presentationStopped) return;
        ShellProjection.Changed -= OnShellProjectionChanged; engine.Snapshot -= QueueSnapshot;
        engine.TaskAlertSound -= PlayTaskAlertSound;
        foregroundBeforeBarClick = null;
        CancelTaskbarPreparation();
        presentationStopped = true; DismissAlert(layoutNow: false); ClearAlertViews(); ResetTaskbarFace(); CancelHiddenHover(); CancelMove(); StopRendering(); DisposeOcclusion(); DisposeBackdrop(); motion.Dispose(); collapse.Stop(); foreach (var view in CompactQuotas(false).Concat(CompactQuotas(true))) view.Numbers.Stop();
        ClearAlertHoverArea();
        if (decoration != null) { decoration.Close(); decoration = null; }
        foreach (var clock in pageClocks) clock.Dispose(); pageClocks.Clear();
        DisposeAppearance(); DisposePresence();
        displays.Changed -= DisplayTopologyChanged; displays.Dispose();
    }
    private async Task Send(string method, object? parameters = null)
    {
        try { await engine.SendAsync(method, parameters); }
        catch (Exception ex) when (ex is IOException or OperationCanceledException or InvalidOperationException) { }
    }
    internal void ReceiveSnapshot(EngineSnapshot snapshot) { Render(snapshot); PresentTaskAlerts(snapshot); }
    private EngineSnapshot? queuedSnapshot;
    /// Snapshots rendered, the expanded panel's builds and measures; read by the presentation checks.
    internal int SnapshotRenders { get; private set; }
    internal int PanelBuilds { get; private set; }
    internal int PanelMeasures { get; private set; }
    internal bool PanelDirty => panelDirty;
    internal ulong RenderedSequence => latest?.Sequence ?? 0;
    /// A burst of snapshots renders once, with the newest. The engine still
    /// hands every snapshot to its other subscribers, so notices are unaffected.
    private void QueueSnapshot(EngineSnapshot value)
    {
        if (Interlocked.Exchange(ref queuedSnapshot, value) == null) Dispatcher.InvokeAsync(RenderQueuedSnapshot);
        // A quiet snapshot may replace this one before the panel draws. Keep the notice and its own rows together.
        if (value.Notices.Count > 0 || value.AlertTaskId != null) Dispatcher.InvokeAsync(() => PresentTaskAlerts(value));
    }
    private void RenderQueuedSnapshot()
    {
        if (Interlocked.Exchange(ref queuedSnapshot, null) is { } value) Render(value);
    }
    /// Whether the panel follows each snapshot: while it is open or still
    /// fading, and until it has been measured once.
    private bool PanelLive => expanded || !InTaskbarMode && (lastFrame.Content > 0 || panelSize == null);
    private bool panelDirty;
    private bool taskbarRebuildRows, taskbarRowsChanged, taskbarRowActionsChanged;
    private (double Width, double Height)? panelSize;

    // Dismissed progress hints, by module, until that module's setup stage changes.
    private readonly Dictionary<string, string> dismissedProgressHints = new(StringComparer.Ordinal);
    private string? progressHintProvider;

    /// One line over the tasks while a module's task runs but its progress
    /// ring still needs a step in the app.
    private void UpdateProgressHint(EngineSnapshot snapshot)
    {
        var modules = snapshot.Modules ?? [];
        foreach (string key in dismissedProgressHints.Keys.ToArray())
            if (modules.FirstOrDefault(value => value.Provider == key)?.ProgressGuide?.Stage != dismissedProgressHints[key]) dismissedProgressHints.Remove(key);
        var running = snapshot.Presentation?.Rows.Where(row => row.Phase is not ("completed" or "interrupted")).Select(row => row.Provider).ToHashSet(StringComparer.Ordinal) ?? [];
        var module = modules.FirstOrDefault(value => value.Enabled && value.ProgressGuide is { Attention: true, Summary: not null } guide
            && (running.Contains(value.Provider) || value.ProgressApprovals is { Count: > 0 }) && !dismissedProgressHints.ContainsKey(value.Provider));
        progressHintProvider = module?.Provider;
        if (module?.ProgressGuide is not { } shown) { ProgressHint.Visibility = Visibility.Collapsed; return; }
        string text = module.ProgressAttentionTitle(shown.Summary!);
        ProgressHintText.Text = text; AutomationProperties.SetName(ProgressHint, text);
        ProgressHintOpen.Content = ui.Text("progress_guide.hint.open");
        AutomationProperties.SetName(ProgressHintOpen, ui.Text("progress_guide.hint.open"));
        AutomationProperties.SetName(ProgressHintClose, ui.Text("progress_guide.hint.close"));
        ProgressHint.Visibility = Visibility.Visible;
    }
    private void OnProgressHintOpen(object sender, RoutedEventArgs e)
    {
        if (progressHintProvider is string provider) OpenModuleSettings(provider);
    }
    private void OnProgressHintClose(object sender, RoutedEventArgs e)
    {
        if (progressHintProvider is not string provider || latest?.Modules?.FirstOrDefault(value => value.Provider == provider)?.ProgressGuide is not { } guide) return;
        dismissedProgressHints[provider] = guide.Stage;
        if (latest != null) UpdateProgressHint(latest);
    }

    private void Render(EngineSnapshot snapshot)
    {
        if (presentationStopped) return;
        SnapshotRenders++;
        bool linksChanged = !(latest?.ActivityLinks ?? []).SequenceEqual(snapshot.ActivityLinks ?? []);
        bool openingChanged = !(latest?.OpeningActivityIDs ?? []).SequenceEqual(snapshot.OpeningActivityIDs ?? []);
        bool first = latest == null;
        latest = snapshot;
        var panelLabels = (StatusLabel.Text, StatusLabel.Visibility, ProgressHintText.Text, ProgressHint.Visibility, appButtonsSignature);
        bool hideChanged = UpdateCollapsedVisibility();
        openingActivityContexts.IntersectWith((snapshot.ActivityLinks ?? []).Select(link => link.Context));
        ApplyNavigationFailure(snapshot.NavigationError);
        UpdateAppButtons();
        UpdateProgressHint(snapshot);
        if (InTaskbarMode && panelLabels != (StatusLabel.Text, StatusLabel.Visibility, ProgressHintText.Text, ProgressHint.Visibility, appButtonsSignature))
            taskbarPreparedSize = null;
        if (snapshot.Presentation is not EnginePresentation presentation) { SetStatus(ui.Text("windows.restart_required")); return; }
        // Core decides what Mark All Read clears: unread endings and unconfirmed tasks.
        MarkReadButton.IsEnabled = CanMarkAllRead = presentation.CanMarkRead ?? presentation.Rows.Any(row => row.Unread && row.Phase is "completed" or "interrupted");
        UpdateCompactBar();
        // New row choices redraw the page even when the rows are the same.
        bool choicesChanged = ApplyPanelChoices(snapshot);
        bool rowsChanged = !rows.SequenceEqual(presentation.Rows);
        if (rowsChanged || choicesChanged) { rows = presentation.Rows; page = Math.Clamp(page, 0, PageCount - 1); }
        string countShown = TasksCount.Text, pageShown = PageNumber.Text; var pagerShown = PageControls.Visibility;
        TasksCount.Text = presentation.TaskCountText ?? "—";
        UpdatePager();
        // A new count or page label can widen the task header.
        bool panelChanged = first || countShown != TasksCount.Text || pageShown != PageNumber.Text || pagerShown != PageControls.Visibility;
        if (!PanelLive)
        {
            // Keep the hidden controls until preparation or opening needs the changes.
            panelDirty = true;
            if (InTaskbarMode)
            {
                taskbarRebuildRows |= choicesChanged;
                taskbarRowsChanged |= rowsChanged;
                taskbarRowActionsChanged |= linksChanged || openingChanged;
                if (panelChanged || rowsChanged || choicesChanged) taskbarPreparedSize = null;
            }
        }
        else
        {
            double previousTaskHeight = TaskPages.Height;
            if (panelDirty) { panelDirty = false; BuildPage(false, 0); panelChanged = true; }
            else if (choicesChanged) { BuildPage(false, 0); panelChanged = true; }
            else if (rowsChanged) { if (!UpdatePageInPlace()) BuildPage(false, 0); panelChanged = true; }
            else if (linksChanged || openingChanged) foreach (var row in TaskRowsIn(TaskPages)) BindTaskAction(row);
            panelChanged |= RenderPanel(snapshot);
            if (InTaskbarMode && TaskPages.Height != previousTaskHeight) panelChanged = true;
        }
        // Only a new size relays the island; values redraw within their footprint.
        var size = InTaskbarMode ? (Header: 0.0, Strip: 0.0) : MeasureCompactBar();
        if (hideChanged || panelChanged || laidOutCompactSize != size) Relayout(compactSize: size);
        QueueTaskbarPreparation();
    }
    /// Builds a panel that skipped snapshots while collapsed, from the latest one.
    private void RefreshDirtyPanel()
    {
        if (!panelDirty || latest?.Presentation is not EnginePresentation presentation) return;
        panelDirty = false;
        ApplyPanelChoices(latest);
        rows = presentation.Rows; page = Math.Clamp(page, 0, PageCount - 1);
        // Rows that changed meanwhile draw their final state, as rows built while hidden did.
        if (!InTaskbarMode || currentPage == null || taskbarRebuildRows || taskbarRowsChanged && !UpdatePageInPlace())
        {
            BuildPage(false, 0, settled: true);
            taskbarPreparedSize = null;
        }
        else if (taskbarRowActionsChanged && !taskbarRowsChanged)
            foreach (var row in TaskRowsIn(TaskPages)) BindTaskAction(row);
        taskbarRebuildRows = taskbarRowsChanged = taskbarRowActionsChanged = false;
        UpdatePager();
        if (RenderPanel(latest)) taskbarPreparedSize = null;
    }
    /// Rebuilds the panel now when it shows, or at its next opening.
    private void InvalidatePanel(bool rebuildRows)
    {
        if (latest == null) return;
        if (!PanelLive) { panelDirty = true; if (InTaskbarMode) taskbarRebuildRows |= rebuildRows; return; }
        if (rebuildRows) BuildPage(false, 0);
        RenderPanel(latest);
    }
    /// The page shows the same tasks in the same order: each row takes its new
    /// values in place, keeping its control and motion. Otherwise it is rebuilt.
    private bool UpdatePageInPlace()
    {
        if (currentPage is not { } shown || shown.Children.Count != 1 || shown.Children[0] is not StackPanel content) return false;
        var values = rows.Skip(page * PageSize).Take(PageSize).ToArray();
        var controls = content.Children.OfType<TaskRow>().ToArray();
        if (values.Length == 0 || controls.Length != content.Children.Count || controls.Length != values.Length) return false;
        for (int index = 0; index < values.Length; index++)
        {
            var current = ((TaskRowState)controls[index].DataContext).Value;
            if (current.Id != values[index].Id || current.Provider != values[index].Provider) return false;
        }
        AutomationProperties.SetName(shown, ui.Text(rows.Count > PageSize ? "activity.page_region" : "activity.task_list"));
        TaskPages.Height = RowsHeight(rows.Count);
        measuredRowsWidth = 0;
        for (int index = 0; index < values.Length; index++)
        {
            controls[index].Update(values[index], panelOptions); BindTaskAction(controls[index]);
            measuredRowsWidth = Math.Max(measuredRowsWidth, controls[index].IdealWidth());
        }
        return true;
    }
    private FrameworkElement? DeepSeekStatus(EngineSnapshot snapshot)
    {
        if (snapshot.DeepseekConnection is not { Status: not null } connection) return null;
        bool Current(string action) => !presentationStopped && !engine.IsConnectionClosed &&
            latest?.DeepseekConnection is { Status: not null } current && current.Context == connection.Context &&
            current.Status.Actions.Any(value => value.Kind == action && value.Enabled);
        return new DeepSeekBalanceStatusView(connection.Status, async () =>
        {
            if (!Current("retry")) return;
            try { await engine.SendAsync("retryDeepSeekBalance", new { balanceContext = connection.Context }); }
            catch (Exception error) when (error is IOException or OperationCanceledException or InvalidOperationException)
            { if (!presentationStopped) SetStatus(ui.Text("windows.connection.refresh_failed")); }
        }, () => { if (Current("settings")) { DismissForSettings(); ProviderSettingsRequested?.Invoke("deepseek"); } });
    }
    private Action? DeepSeekConnectAction(EngineSnapshot snapshot)
    {
        if (snapshot.DeepseekConnection is not DeepSeekConnection connection || snapshot.Wallet?.Dial?.ConnectTitle == null ||
            connection.Mode != "apiKey" && (!connection.WebAvailable || canConnectDeepSeekWeb?.Invoke() != true)) return null;
        return () =>
        {
            if (presentationStopped || engine.IsConnectionClosed || latest?.DeepseekConnection is not DeepSeekConnection current ||
                current.Context != connection.Context || latest.Wallet?.Dial?.ConnectTitle == null) return;
            if (current.Mode == "apiKey") { DismissForSettings(); ProviderSettingsRequested?.Invoke("deepseek"); }
            else if (current.WebAvailable && canConnectDeepSeekWeb?.Invoke() == true) DeepSeekWebSignInRequested?.Invoke(current.Context);
        };
    }
    private FrameworkElement? QuotaStatus(DashboardProvider? provider)
    {
        if (provider == null) return null;
        var status = provider.Status is { State: not "hidden" } connection
            ? new QuotaConnectionView(provider.Provider, connection, ui, () => RetryProviderQuota(provider.Provider),
                () => { DismissForSettings(); ProviderSettingsRequested?.Invoke(provider.Provider); }) : null;
        return QuotaConnectionView.WithGroup(provider, status);
    }
    private async Task RetryProviderQuota(string provider)
    {
        try { await engine.SendAsync("retryQuota", new { provider }); }
        catch (Exception error) when (error is IOException or OperationCanceledException or InvalidOperationException)
        { SetStatus(ui.Text("windows.connection.refresh_failed")); }
    }
    private void UpdatePager()
    {
        int count = PageCount;
        PageControls.Visibility = count > 1 ? Visibility.Visible : Visibility.Collapsed;
        PageNumber.Text = $"{page + 1} / {count}";
        PreviousPage.IsEnabled = page > 0; NextPage.IsEnabled = page + 1 < count;
    }
    private void ChangePage(int delta)
    {
        int target = Math.Clamp(page + delta, 0, PageCount - 1);
        if (target == page) return;
        page = target; BuildPage(DecorationsAnimate, Math.Sign(delta)); UpdatePager(); Relayout();
    }
    private void BuildPage(bool animate, int direction, bool settled = false)
    {
        PanelBuilds++;
        foreach (var clock in pageClocks) clock.Dispose(); pageClocks.Clear();
        RevealHost? outgoing = currentPage;
        var content = new StackPanel { VerticalAlignment = VerticalAlignment.Top };
        var incoming = new RevealHost { VerticalAlignment = VerticalAlignment.Top, RenderTransform = new TranslateTransform() };
        incoming.Children.Add(content); incoming.SetAccessible(true);
        AutomationProperties.SetName(incoming, ui.Text(rows.Count > PageSize ? "activity.page_region" : "activity.task_list"));
        TaskPages.Height = RowsHeight(rows.Count);
        measuredRowsWidth = 0;
        int index = 0;
        foreach (var value in rows.Skip(page * PageSize).Take(PageSize))
        {
            var row = new TaskRow(value, panelOptions, settled, showsDelegations: true, ui: ui) { Language = Language, Margin = new Thickness(0, index++ == 0 ? 0 : 2, 0, 0) };
            BindTaskAction(row);
            content.Children.Add(row); measuredRowsWidth = Math.Max(measuredRowsWidth, row.IdealWidth());
        }
        if (rows.Count == 0)
        {
            var empty = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(9, 8, 9, 8) };
            empty.Children.Add(new IconGlyph { Symbol = "moon", Ink = PacerPalette.Secondary, Width = 28, Height = 28 });
            empty.Children.Add(new TextBlock { Text = ui.Text("activity.no_tasks"), FontSize = 12, FontWeight = FontWeights.Medium,
                Foreground = PacerPalette.Secondary, Margin = new Thickness(10, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center });
            content.Children.Add(empty);
        }
        if (outgoing != null)
        {
            outgoing.IsEnabled = false; outgoing.IsHitTestVisible = false; outgoing.SetAccessible(false);
            KeyboardNavigation.SetTabNavigation(outgoing, KeyboardNavigationMode.None);
            if (outgoing.IsKeyboardFocusWithin) Keyboard.ClearFocus();
        }
        TaskPages.Children.Clear(); currentPage = incoming;
        if (animate && outgoing != null)
        {
            TaskPages.Children.Add(outgoing);
            var fade = PageAnimation(outgoing.Opacity, 0);
            pageClocks.Add(new(fade, clock => outgoing.ApplyAnimationClock(OpacityProperty, clock), () => TaskPages.Children.Remove(outgoing)));
            var transform = (TranslateTransform)outgoing.RenderTransform;
            pageClocks.Add(new(PageAnimation(transform.X, -direction * 18), clock => transform.ApplyAnimationClock(TranslateTransform.XProperty, clock)));
            pageClocks.Add(new(PageAnimation(0, 1), clock => incoming.ApplyAnimationClock(OpacityProperty, clock)));
            pageClocks.Add(new(PageAnimation(direction * 18, 0), clock => ((TranslateTransform)incoming.RenderTransform).ApplyAnimationClock(TranslateTransform.XProperty, clock)));
        }
        TaskPages.Children.Add(incoming);
    }
    private static IEnumerable<TaskRow> TaskRowsIn(DependencyObject parent)
    {
        for (int index = 0; index < VisualTreeHelper.GetChildrenCount(parent); index++)
        {
            var child = VisualTreeHelper.GetChild(parent, index);
            if (child is TaskRow row) yield return row;
            else foreach (var nested in TaskRowsIn(child)) yield return nested;
        }
    }
    private void BindTaskAction(TaskRow row)
    {
        var state = (TaskRowState)row.DataContext;
        var link = latest?.ActivityLinks?.FirstOrDefault(value => value.ActivityID == state.Value.Id && value.Provider == state.Value.Provider);
        bool harness = state.Value.Provider == "deepseek" && harnessAvailable;
        bool available = link != null && (state.Value.Provider != "deepseek" || harness) &&
            !openingActivityContexts.Contains(link.Context) && latest?.OpeningActivityIDs?.Contains(state.Value.Id) != true;
        row.SetOpenAction(available ? () => _ = OpenConversationTaskAsync(row, link!) : null,
            available ? state.AccessibleName + "\n" + ui.Text("common.open_chat") : ui.Text("activity.no_link"), DecorationsAnimate);
        var rendered = latest;
        void Stop(string id)
        {
            if (!id.StartsWith("remote-ssh-", StringComparison.Ordinal)) _ = Send("stopDelegation", new { activityID = id });
            else if (ConnectionActions.StopSourceContext(id, rendered, engine.LatestSnapshot) is string context)
                _ = Send("stopDelegation", new { activityID = id, context });
        }
        row.SetStopAction(state.Value.Delegations is { Count: > 0 } && !presentationStopped ? Stop : null, ui.Text("delegation.stop"));
    }
    /// The main window's Overview lists the same rows; a click there opens the
    /// task through the same prepared navigation as a row on the island.
    internal bool CanOpenFromWindow(EngineTaskRow value)
    {
        var link = latest?.ActivityLinks?.FirstOrDefault(item => item.ActivityID == value.Id && item.Provider == value.Provider);
        return !presentationStopped && link != null && (value.Provider != "deepseek" || harnessAvailable) &&
            !openingActivityContexts.Contains(link.Context) && latest?.OpeningActivityIDs?.Contains(value.Id) != true;
    }
    internal async Task OpenFromWindowAsync(EngineTaskRow value)
    {
        var link = latest?.ActivityLinks?.FirstOrDefault(item => item.ActivityID == value.Id && item.Provider == value.Provider);
        if (link == null || !CanOpenFromWindow(value) || !openingActivityContexts.Add(link.Context)) return;
        ClearNavigationError();
        try
        {
            var plan = await engine.QueryAsync<EngineNavigationPlan>("prepareActivityOpen", new { context = link.Context });
            if (!CurrentConversationLink(link) || plan.Context != link.Context || plan.Provider != link.Provider) return;
            bool opened = await openConversation(plan, value);
            if (!CurrentConversationLink(link)) return;
            if (!opened)
            {
                await ReportNavigationFailureAsync(ui.Text(link.Provider == "deepseek"
                    ? desktopApplications?.CanOpenHarness == true ? "windows.app.open_failed" : "deepseek.app_missing"
                    : "activity.open_failed"), link.Context);
                return;
            }
            try { await engine.SendAsync("completeActivityOpen", new { context = link.Context }); }
            catch (Exception error) when (error is IOException or OperationCanceledException or EngineCommandException) { }
        }
        catch (Exception error) when (error is IOException or OperationCanceledException or InvalidOperationException)
        {
            if (CurrentConversationLink(link)) await ReportNavigationFailureAsync(ui.Text(error is EngineCommandException command ? command.Code switch {
                "missingClaudeHost" => "activity.claude_host_missing", "missingCodexHost" => "activity.codex_host_missing",
                "missingAntigravityCliHost" => "activity.antigravity_cli_host_missing",
                "remoteAntigravityCli" => "activity.antigravity_cli_remote", _ => "activity.open_failed"
            } : "activity.open_failed"), link.Context);
        }
        finally
        {
            await Send("cancelActivityOpen", new { context = link.Context });
            openingActivityContexts.Remove(link.Context);
        }
    }
    private bool CurrentConversationAction(TaskRow control, EngineActivityLink link) => !presentationStopped && expanded && Expanded.IsAccessible &&
        currentPage?.IsAccessible == true && currentPage.IsAncestorOf(control) && latest?.ActivityLinks?.Contains(link) == true;
    private bool CurrentConversationLink(EngineActivityLink link) => !presentationStopped && latest?.ActivityLinks?.Contains(link) == true;
    private bool CurrentConversationPanel(EngineActivityLink link) => CurrentConversationLink(link) && expanded && Expanded.IsAccessible &&
        currentPage?.IsAccessible == true && rows.Skip(page * PageSize).Take(PageSize).Any(row => row.Id == link.ActivityID);
    private async Task OpenConversationTaskAsync(TaskRow control, EngineActivityLink link)
    {
        if (!CurrentConversationAction(control, link) || !openingActivityContexts.Add(link.Context)) return;
        ClearNavigationError();
        foreach (var row in TaskRowsIn(TaskPages)) BindTaskAction(row);
        try
        {
            var plan = await engine.QueryAsync<EngineNavigationPlan>("prepareActivityOpen", new { context = link.Context });
            if (!CurrentConversationPanel(link) || plan.Context != link.Context || plan.Provider != link.Provider) return;
            bool opened = await openConversation(plan, rows.First(row => row.Id == link.ActivityID));
            if (!CurrentConversationLink(link)) return;
            if (!opened) {
                await ReportNavigationFailureAsync(ui.Text(link.Provider == "deepseek"
                    ? desktopApplications?.CanOpenHarness == true ? "windows.app.open_failed" : "deepseek.app_missing"
                    : "activity.open_failed"), link.Context);
                return;
            }
            if (CurrentConversationPanel(link) && (!InTaskbarMode || !pinned)) DismissForSettings();
            // A source/ending token survives unrelated rate ticks. The engine
            // rejects a newer turn or changed source rather than clearing it.
            try { await engine.SendAsync("completeActivityOpen", new { context = link.Context }); }
            catch (Exception error) when (error is IOException or OperationCanceledException or EngineCommandException) { }
        }
        catch (Exception error) when (error is IOException or OperationCanceledException or InvalidOperationException)
        {
            if (CurrentConversationLink(link)) await ReportNavigationFailureAsync(ui.Text(error is EngineCommandException command ? command.Code switch {
                "missingClaudeHost" => "activity.claude_host_missing", "missingCodexHost" => "activity.codex_host_missing",
                "missingAntigravityCliHost" => "activity.antigravity_cli_host_missing",
                "remoteAntigravityCli" => "activity.antigravity_cli_remote", _ => "activity.open_failed"
            } : "activity.open_failed"), link.Context);
        }
        finally
        {
            await Send("cancelActivityOpen", new { context = link.Context });
            openingActivityContexts.Remove(link.Context);
            if (!presentationStopped) foreach (var row in TaskRowsIn(TaskPages)) BindTaskAction(row);
        }
    }
    private Task<bool> OpenConversationAsync(EngineNavigationPlan plan, EngineTaskRow row)
    {
        if (row.Provider == "deepseek") return Task.FromResult(plan.Kind is "application" or "demo" &&
            plan.Url == null && plan.WebUrl == null && plan.Pid == null && plan.Started == null && plan.SshHost == null && desktopApplications?.Open("deepseek") == true);
        if (plan.Kind != "demo") return desktopApplications?.OpenConversationAsync(plan,
            engine, () => !presentationStopped && latest?.ActivityLinks?.Any(link => link.Context == plan.Context && link.ActivityID == row.Id) == true)
            ?? Task.FromResult(false);
        if (!demo) return Task.FromResult(false);
        var content = new StackPanel { Margin = new Thickness(32) };
        content.Children.Add(new TextBlock { Text = ui.Text("demo.chat_heading"), Foreground = PacerPalette.Secondary });
        content.Children.Add(new TextBlock { Text = row.Title, FontSize = 26, FontWeight = FontWeights.SemiBold, Margin = new Thickness(0, 22, 0, 14) });
        content.Children.Add(new TextBlock { Text = row.Status, Margin = new Thickness(0, 0, 0, 14) });
        content.Children.Add(new TextBlock { Text = ui.Text("demo.chat_detail"), TextWrapping = TextWrapping.Wrap, Foreground = PacerPalette.Secondary });
        var dialog = new Window { Title = ui.Text("demo.chat_title"), Width = 560, Height = 320, Content = content, Owner = this,
            FontFamily = FontFamily, Language = Language, Foreground = Brushes.White, Background = new SolidColorBrush(Color.FromRgb(25, 25, 27)), WindowStartupLocation = WindowStartupLocation.CenterOwner };
        var back = new Button { Content = ui.Text("demo.return"), HorizontalAlignment = HorizontalAlignment.Left, Margin = new Thickness(0, 22, 0, 0), Padding = new Thickness(14, 6, 14, 6) };
        back.Click += (_, _) => { dialog.Close(); Reveal(); }; content.Children.Add(back); WindowRendering.Prepare(dialog); dialog.Show();
        return Task.FromResult(true);
    }
    private static DoubleAnimationUsingKeyFrames PageAnimation(double from, double to)
    {
        var animation = new DoubleAnimationUsingKeyFrames { Duration = TimeSpan.FromSeconds(0.18) };
        animation.KeyFrames.Add(new DiscreteDoubleKeyFrame(from, KeyTime.FromTimeSpan(TimeSpan.Zero)));
        animation.KeyFrames.Add(new SplineDoubleKeyFrame(to, KeyTime.FromTimeSpan(TimeSpan.FromSeconds(0.18)), new KeySpline(0.42, 0, 0.58, 1)));
        return animation;
    }
}
