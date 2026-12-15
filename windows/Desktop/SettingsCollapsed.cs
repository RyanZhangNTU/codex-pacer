using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media;

namespace CodexPacer.Windows;

internal sealed partial class SettingsWindow
{
    private CompactLayoutEditorView? compactEditor;
    private TextBlock? compactIconsDetail;
    private StackPanel? compactGroups, compactWarningOptions;
    private readonly Dictionary<string, ComboBox> compactChoices = new();
    private CompactProjection? compactProjection;
    private bool SingleTaskbarIcon => session.Current.TaskbarMode && compactProjection?.Settings?.SeparateIcons != true;
    private bool revealQuota;

    private void OnShellProjectionChanged(string method)
    {
        if (method.Length > 0 && method != "projectCompactBar" && method != "projectExpandedPanel") return;
        _ = Dispatcher.InvokeAsync(() =>
        {
            if (!IsVisible) return;
            if (ExpandedEditorOpen)
            {
                if (panelEditor == null || panelTiles.Count == 0) RebuildPane("layout");
                RefreshValues(); return;
            }
            if (method == "projectExpandedPanel") return;
            if (activePane is "notifications" or "deepseek") { RefreshValues(); return; }
            if (!CollapsedEditorOpen) return;
            if (compactEditor == null || compactTiles.Count == 0) { RebuildPane("layout"); RefreshValues(); }
            else RefreshValues();
        });
    }
    private void ClearCollapsed()
    {
        compactEditor?.CancelGesture(); if (compactEditor != null) compactEditor.IsEnabled = false;
        compactEditor = null; compactIconsDetail = null; compactChoices.Clear(); compactProjection = null;
        compactGroups = compactWarningOptions = null;
        quotaMenus.Clear(); creditBarMenus.Clear(); quotaPanel = null; quotaCardState = null; quotaSummary = null;
        compactTiles.Clear(); compactInspector = null; compactInspectorTitle = null; compactInspectorToggle = null; compactInspectorIcon = null; compactNotice = null;
        compactInspectorPanels.Clear();
        compactSegments.Clear();
        if (!CollapsedEditorOpen) revealQuota = false;
    }
    private async Task NavigateToQuotaAsync()
    {
        await NavigateAsync("layout", "collapsedBar");
        if (sourceClosed || !CollapsedEditorOpen) return;
        revealQuota = true; RevealQuota();
    }
    /// The DeepSeek page's ring link lands on the rings' settings, as on the Mac.
    private void RevealQuota()
    {
        if (!revealQuota || compactInspector == null) return;
        revealQuota = false;
        compactSelected = compactProjection?.DeepSeekRing;
        RefreshValues();
        var inspector = compactInspector;
        _ = Dispatcher.InvokeAsync(() =>
        {
            if (sourceClosed || !CollapsedEditorOpen || !ReferenceEquals(compactInspector, inspector)) return;
            inspector.BringIntoView();
        }, System.Windows.Threading.DispatcherPriority.Loaded);
    }
    private string[] CompactProviders() => NativeCompactBar.Providers(session.Current, engine?.LatestSnapshot);
    private NativeCompactBar LayoutBar => session.Current.TaskbarMode ? NativeCompactBar.Taskbar : NativeCompactBar.Shared;
    private CompactProjection ReadCompact(bool taskbar = false) => (taskbar ? NativeCompactBar.Taskbar : NativeCompactBar.Shared)
        .Read(session.Current, ui.Language, CompactProviders(), engine?.LatestSnapshot?.CompactContext, session: session);
    private async Task EditCompact(CompactEdit edit)
    {
        if (sourceClosed || !CollapsedEditorOpen || busy || compactEditor?.IsVisible != true) return;
        bool removingQuota = edit.Kind == "hide" && edit.Component == compactSelected && edit.Component?.StartsWith("quota:", StringComparison.Ordinal) == true;
        bool taskbar = session.Current.TaskbarMode;
        var bar = LayoutBar;
        CompactProjection? edited = null;
        var snapshot = engine?.LatestSnapshot ?? ShellProjection.Client?.LatestSnapshot;
        if (snapshot == null) return;
        var result = await Change(async p =>
        {
            if (p.TaskbarMode != taskbar) return p;
            edited = await bar.ReadAsync(p, ui.Language, NativeCompactBar.Providers(p, snapshot), snapshot.CompactContext, action: edit);
            return edited.Apply(p, taskbar);
        });
        if (result != PreferencesApplyResult.Applied)
        {
            quotaCardState = null;
            RefreshValues();
            return;
        }
        if (edited == null) return;
        if (edited.AddedQuota is { } added) compactSelected = added;
        else if (removingQuota && !SingleTaskbarIcon)
            compactSelected = edited.QuotaIds.FirstOrDefault();
        RefreshValues();
    }
    private readonly Dictionary<string, LibraryTile> compactTiles = new();
    private readonly Dictionary<string, FrameworkElement> compactInspectorPanels = new();
    private Border? compactInspector, compactInspectorIcon, compactNotice;
    private TextBlock? compactInspectorTitle;
    private Button? compactInspectorToggle;
    private TextBlock? quotaSummary;
    private string? compactSelected;
    /// The component the Layout inspector describes; read by the presentation checks.
    internal string? CompactSelected => compactSelected;

    private Button? compactInfoButton;
    // Each component choice's segments, by option and value.
    private readonly Dictionary<string, Dictionary<string, RadioButton>> compactSegments = new();

    /// The desktop preview and component library share one selection and inspector.
    private void BuildCollapsed()
    {
        bool taskbar = session.Current.TaskbarMode;
        var projection = ReadCompact(taskbar); compactProjection = projection;
        if (projection.Components.Length == 0)
        {
            form.Children.Add(Detail(!LayoutBar.HasFailure ? "…" : ui.Text("windows.connection.refresh_failed")));
            return;
        }
        compactEditor = new CompactLayoutEditorView(ui, Resources, EditCompact, taskbar) { Margin = new Thickness(0, 0, 0, taskbar ? 8 : 22) }; editors.Add(compactEditor);
        var restore = new Button { Content = ui.Text("common.restore_defaults") };
        Identify(restore, "compact.restore", ui.Text("common.restore_defaults")); editors.Add(restore);
        restore.Click += async (_, _) => { if (CollapsedEditorOpen && restore.IsEnabled && restore.IsVisible) { await EditCompact(new("restore")); RefreshValues(); } };
        if (taskbar)
        {
            var icons = SegmentChoices("compact.icons", "layout.icons", compactSegments["icons"] = new(),
                [("single", "layout.icons.single"), ("separate", "layout.icons.separate")],
                value => EditCompact(new("icons", Value: value)));
            form.Children.Add(Card(InfoRow(ui.Text("layout.icons"), icons)));
            form.Children.Add(compactIconsDetail = CardFooter(""));
        }
        else AddEditorHint("main.collapsed.subtitle", restore);
        form.Children.Add(compactEditor);
        if (taskbar) AddEditorHint("windows.taskbar_layout_hint", restore);
        compactEditor.ComponentSelected += SelectCompactComponent;
        var columns = new Grid();
        columns.ColumnDefinitions.Add(new ColumnDefinition()); columns.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(14) }); columns.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(264) });
        var library = new StackPanel(); library.Children.Add(SectionTitle(ui.Text("main.collapsed.components")));
        compactGroups = new StackPanel { Margin = new Thickness(14) };
        ArrangeCompactGroups(compactGroups, projection);
        library.Children.Add(Card(compactGroups)); columns.Children.Add(library);
        var inspector = new StackPanel(); inspector.Children.Add(SectionTitle(ui.Text("main.collapsed.selected")));
        inspector.Children.Add(compactInspector = Card(BuildCompactInspector()));
        Grid.SetColumn(inspector, 2); columns.Children.Add(inspector);
        form.Children.Add(columns);
        RevealQuota();
    }

    private void ArrangeCompactGroups(StackPanel groups, CompactProjection projection)
    {
        // Reuse the tile buttons when the icon choice changes.
        foreach (var grid in groups.Children.OfType<UniformGrid>()) grid.Children.Clear();
        groups.Children.Clear();
        if (SingleTaskbarIcon)
        {
            AddTiles(["activity"], ui.Text("layout.icons.when_busy"));
            AddTiles(["quotaComponent"], ui.Text("layout.icons.when_idle"));
            AddTiles(["warnings"], ui.Text("layout.icons.when_warning"));
        }
        else if (session.Current.TaskbarMode) AddTiles(projection.Groups.SelectMany(group => group.Components));
        else foreach (var group in projection.Groups) AddTiles(group.Components, group.Label);

        void AddTiles(IEnumerable<string> ids, string? label = null)
        {
            if (label != null)
            {
                var heading = Label(label, 11.5); heading.Margin = new Thickness(0, groups.Children.Count == 0 ? 0 : 14, 0, 7);
                heading.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary"); AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level3);
                groups.Children.Add(heading);
            }
            // One Icon's three groups hold one tile each, so each spans the row like a list of choices, as on the Mac.
            var tiles = new UniformGrid { Columns = SingleTaskbarIcon ? 1 : 2, Margin = new Thickness(0, 0, -6, -6) };
            groups.Children.Add(tiles);
            foreach (string id in ids)
                tiles.Children.Add(compactTiles.TryGetValue(id, out var tile) ? tile.Root
                    : id == "quotaComponent" ? QuotaTile() : CompactTile(projection.Components.Single(value => value.Id == id)));
        }
    }

    private FrameworkElement QuotaTile()
    {
        const string id = "quotaComponent";
        var tile = BuildLibraryTile("compact.component." + id, ui.Text("layout.quota_component"), "circle.circle",
            ui.Text("layout.quota_component.detail"), () =>
            {
                if (SingleTaskbarIcon)
                {
                    if (compactEditor?.PrimaryQuota is { } quota) SelectCompactComponent(quota);
                    return;
                }
                var ids = compactProjection?.QuotaIds ?? [];
                if (ids.Length > 0) SelectCompactComponent(ids[(Array.IndexOf(ids, compactSelected) + 1) % ids.Length]);
            // One Icon's quota tile works like its neighbors: the check removes the quota the icon shows.
            }, () => SingleTaskbarIcon && compactEditor?.PrimaryQuota is { } shown ? EditCompact(new("hide", shown)) : EditCompact(new("addQuota")));
        compactTiles[id] = tile;
        tile.Root.Margin = new Thickness(0, 0, 6, 6);
        return tile.Root;
    }

    /// A component in the library: clicking selects it; the round button adds
    /// it to the bar or removes it, and keeps the selection.
    private FrameworkElement CompactTile(CompactComponent component)
    {
        LibraryTile? tile = null;
        tile = BuildLibraryTile("compact.component." + component.Id, component.Label, component.Symbol, component.Detail,
            () => SelectCompactComponent(component.Id),
            async () =>
            {
                if (tile == null || !compactTiles.TryGetValue(component.Id, out var current) || !ReferenceEquals(tile, current)) return;
                bool shown = compactProjection?.Components.FirstOrDefault(value => value.Id == component.Id)?.Shown == true;
                await EditCompact(new(shown ? "hide" : "show", component.Id)); RefreshValues();
            });
        tile.Root.Margin = new Thickness(0, 0, 6, 6);
        compactTiles[component.Id] = tile;
        return tile.Root;
    }

    /// The selected component's card: its name with info, Add or Remove, then the
    /// options that change it.
    private StackPanel BuildCompactInspector()
    {
        var body = new StackPanel();
        var header = new Grid { Margin = new Thickness(14, 12, 14, 8) };
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto }); header.ColumnDefinitions.Add(new ColumnDefinition()); header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        compactInspectorIcon = new Border { Width = 26, Height = 26, CornerRadius = new CornerRadius(7), Margin = new Thickness(0, 0, 8, 0), VerticalAlignment = VerticalAlignment.Center };
        compactInspectorIcon.SetResourceReference(Border.BackgroundProperty, "SettingsAccentSoft"); header.Children.Add(compactInspectorIcon);
        var titleLine = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        compactInspectorTitle = Label("", 13.5, FontWeights.SemiBold); compactInspectorTitle.TextTrimming = TextTrimming.CharacterEllipsis; compactInspectorTitle.MaxWidth = 120;
        Identify(compactInspectorTitle, "compact.inspector.title", ""); titleLine.Children.Add(compactInspectorTitle);
        quotaSummary = Detail(""); quotaSummary.FontSize = 12; quotaSummary.TextWrapping = TextWrapping.NoWrap;
        quotaSummary.TextTrimming = TextTrimming.CharacterEllipsis; quotaSummary.Margin = new Thickness(14, 0, 14, 8);
        var box = InfoBox(""); box.Margin = new Thickness(14, 0, 14, 10);
        compactInfoButton = InfoButton(ui.Text("main.collapsed.selected"), box, "compact.inspector"); titleLine.Children.Add(compactInfoButton);
        Grid.SetColumn(titleLine, 1); header.Children.Add(titleLine);
        compactInspectorToggle = new Button { VerticalAlignment = VerticalAlignment.Center }; Identify(compactInspectorToggle, "compact.inspector.toggle", "");
        compactInspectorToggle.Click += async (_, _) =>
        {
            if (compactSelected == null || compactProjection == null || !compactInspectorToggle.IsVisible) return;
            bool shown = compactProjection.Components.FirstOrDefault(value => value.Id == compactSelected)?.Shown == true;
            await EditCompact(new(shown ? "hide" : "show", compactSelected)); RefreshValues();
        };
        editors.Add(compactInspectorToggle); Grid.SetColumn(compactInspectorToggle, 2); header.Children.Add(compactInspectorToggle);
        body.Children.Add(header); body.Children.Add(quotaSummary); body.Children.Add(box);
        compactInspectorPanels["box"] = box;
        compactNotice = LibraryNotice("compact.inspector.notice"); body.Children.Add(compactNotice);

        Grid Option(string titleKey, UIElement choice, string? info = null, string? id = null)
        { var row = InfoRow(ui.Text(titleKey), choice, info, id: id); return row; }
        Border Hair() => Hairline(14);
        // A component choice in its own row, kept to hide or disable it later.
        StackPanel Choice(string id, string titleKey, UIElement control, string? info = null)
        {
            var host = new StackPanel(); host.Children.Add(Hair());
            if (control is CompactSegmentTrack track)
            {
                host.Children.Add(CompactInspectorRow(CompactSegmentOption(ui.Text(titleKey), track, info)));
                if (info != null) AutomationProperties.SetHelpText(track, info);
            }
            else host.Children.Add(Option(titleKey, control, info, "compact.option." + id));
            return host;
        }
        Task Choose(string field, object value)
            => EditCompact(new("option", Field: field, Value: System.Text.Json.JsonSerializer.Serialize(value)));
        (string, string)[] OnOff(string on, string off) => [("on", on), ("off", off)];

        var activity = new StackPanel(); activity.Children.Add(Hair());
        activity.Children.Add(Option("layout.option.single_core", CompactChoice("singleTask", [("stage", "layout.option.single_core.stage"),
            ("count", "layout.option.single_core.count"), ("percent", "layout.option.single_core.percent")],
            value => EditCompact(new("singleTask", Value: value)), "layout.option.single_core")));
        activity.Children.Add(Choice("multiRing", "layout.option.multi_ring", CompactChoice("multiRing", [("service", "layout.option.multi_ring.service"),
            ("average", "layout.option.multi_ring.average"), ("segments", "layout.option.multi_ring.segments")],
            value => Choose("multiRing", value), "layout.option.multi_ring")));
        activity.Children.Add(Choice("multiCore", "layout.option.multi_core", CompactOptionSegments("multiCore", "layout.option.multi_core",
            [("count", "layout.option.multi_core.count"), ("percent", "layout.option.multi_core.percent")], value => Choose("multiCore", value)),
            ui.Text("layout.option.multi_core_hint")));
        activity.Children.Add(Choice("endMark", "layout.option.end_mark", CompactOptionSegments("endMark", "layout.option.end_mark",
            OnOff("layout.option.show", "layout.option.hide"), value => Choose("endMark", value == "on")), ui.Text("layout.option.end_mark_hint")));
        compactInspectorPanels["activity"] = activity; body.Children.Add(activity);

        var status = new StackPanel();
        status.Children.Add(Choice("statusShow", "layout.option.status_show", CompactChoice("statusShow", [("urgent", "layout.option.status_show.urgent"),
            ("stage", "layout.option.status_show.stage"), ("count", "layout.option.status_show.count")], value => Choose("statusShow", value), "layout.option.status_show")));
        status.Children.Add(Choice("statusWidth", "layout.option.status_width", CompactOptionSegments("statusWidth", "layout.option.status_width",
            [("short", "72"), ("medium", "108"), ("long", "160")], value => Choose("statusWidth", value), points: true)));
        compactInspectorPanels["status"] = status; body.Children.Add(status);

        var rate = new StackPanel();
        rate.Children.Add(Choice("rateMeasure", "layout.option.rate_measure", CompactOptionSegments("rateMeasure", "layout.option.rate_measure",
            [("total", "layout.option.rate_measure.total"), ("average", "layout.option.rate_measure.average")], value => Choose("rateMeasure", value))));
        compactInspectorPanels["tps"] = rate; body.Children.Add(rate);

        var first = new StackPanel();
        first.Children.Add(Choice("firstOutput", "layout.option.first_output", CompactOptionSegments("firstOutput", "layout.option.first_output",
            [("latest", "layout.option.first_output.latest"), ("median", "layout.option.first_output.median")], value => Choose("firstOutput", value))));
        compactInspectorPanels["firstOutput"] = first; body.Children.Add(first);

        quotaPanel = new StackPanel();
        compactInspectorPanels["quotaComponent"] = quotaPanel; editors.Add(quotaPanel); body.Children.Add(quotaPanel);
        var clock = new StackPanel();
        clock.Children.Add(Choice("clockShow", "layout.option.clock_show", CompactOptionSegments("clockShow", "layout.option.clock_show",
            [("always", "layout.option.clock_show.always"), ("peak", "layout.option.clock_show.peak")], value => Choose("clockShow", value))));
        compactInspectorPanels["priceClock"] = clock; body.Children.Add(clock);
        // Both taskbar modes use a dot. All modes link to Notifications for the warning choices.
        var warnings = new StackPanel(); warnings.Children.Add(Hair());
        var chooseRow = new Grid();
        chooseRow.ColumnDefinitions.Add(new ColumnDefinition()); chooseRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        chooseRow.Children.Add(Label(ui.Text("main.collapsed.warnings_choose"), 13));
        var chevron = new IconGlyph { Symbol = "chevron.right", Width = 10, Height = 10, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(4, 0, 0, 0) };
        chevron.SetResourceReference(IconGlyph.InkProperty, "SettingsSecondary"); Grid.SetColumn(chevron, 1); chooseRow.Children.Add(chevron);
        var chooseWarnings = new Button { Style = (Style)FindResource("SettingsRowButton"), Content = chooseRow };
        Identify(chooseWarnings, "compact.warnings.choose", ui.Text("main.collapsed.warnings_choose"));
        chooseWarnings.Click += async (_, _) => { if (CollapsedEditorOpen) await NavigateAsync("reminders"); };
        warnings.Children.Add(chooseWarnings);
        compactWarningOptions = new StackPanel(); warnings.Children.Add(compactWarningOptions);
        compactWarningOptions.Children.Add(Choice("warningStyle", "layout.option.warning_style", CompactOptionSegments("warningStyle", "layout.option.warning_style",
            [("capsule", "layout.option.warning_style.capsule"), ("dot", "layout.option.warning_style.dot")], value => Choose("warningStyle", value))));
        compactWarningOptions.Children.Add(Choice("warningLimit", "layout.option.warning_limit", CompactOptionSegments("warningLimit", "layout.option.warning_limit",
            [("2", "layout.option.warning_limit.two"), ("0", "layout.option.warning_limit.all")], value => Choose("warningLimit", value == "2" ? 2 : 0))));
        compactInspectorPanels["warnings"] = warnings; body.Children.Add(warnings);
        return body;
    }
    /// A component choice as the Mac's segmented control; `points` labels widths.
    private Border CompactOptionSegments(string id, string titleKey, (string Value, string Key)[] options, Func<string, Task> edit, bool points = false)
    {
        var track = new CompactSegmentTrack();
        var group = compactSegments[id] = new();
        foreach (var (value, key) in options)
        {
            string text = points ? ui.Text("layout.option.points").Replace("%d", key, StringComparison.Ordinal) : ui.Text(key);
            var choice = track.AddChoice(this, "compact.option." + id, text);
            Identify(choice, "compact.option." + id + "." + value, text); editors.Add(choice); group[value] = choice;
            choice.Checked += async (_, _) =>
            {
                if (synchronizing || !CollapsedEditorOpen || !choice.IsVisible || !choice.IsEnabled || busy) return;
                await edit(value);
            };
        }
        Identify(track, "compact.option." + id, ui.Text(titleKey)); return track;
    }

    /// Selects a component for the inspector, as a click on the bar or a library tile does.
    internal void SelectCompactComponent(string id)
    {
        // A new selection starts with its explanation closed, as on the Mac.
        if (id != compactSelected && compactInfoButton != null && compactInspectorPanels.TryGetValue("box", out var box)) SetInfoShown(compactInfoButton, box, false);
        compactSelected = id; compactEditor?.SetSelected(id);
        bool previous = synchronizing; synchronizing = true;
        try { RefreshCollapsed(); } finally { synchronizing = previous; }
    }
    private ComboBox CompactChoice(string id, (string Value, string Key)[] options, Func<string, Task> edit, string titleKey)
    {
        var combo = new ComboBox { MinWidth = 96, SelectedValuePath = "Tag", VerticalAlignment = VerticalAlignment.Center };
        foreach (var item in options) combo.Items.Add(new ComboBoxItem { Tag = item.Value, Content = ui.Text(item.Key) });
        string title = ui.Text(titleKey);
        Identify(combo, "compact." + id, title); compactChoices[id] = combo; editors.Add(combo);
        combo.SelectionChanged += async (_, _) =>
        {
            if (!synchronizing && !sourceClosed && CollapsedEditorOpen && combo.IsVisible && combo.IsEnabled && !busy &&
                compactChoices.TryGetValue(id, out var current) && ReferenceEquals(current, combo) && combo.SelectedValue is string value)
            {
                bool focus = combo.IsKeyboardFocusWithin;
                await edit(value);
                if (focus && !sourceClosed && CollapsedEditorOpen && combo.IsVisible && combo.IsEnabled) combo.Focus();
            }
        };
        return combo;
    }

    private void RefreshCollapsed()
    {
        if (compactEditor == null) return;
        bool taskbar = session.Current.TaskbarMode;
        var projection = ReadCompact(taskbar);
        if (projection.Components.Length == 0)
        {
            compactEditor.IsEnabled = false;
            // A pending projection may already include a newly added quota.
            if (taskbar) compactTiles["quotaComponent"].Toggle!.IsEnabled = false;
            return;
        }
        bool wasSingle = SingleTaskbarIcon;
        compactProjection = projection;
        bool single = SingleTaskbarIcon;
        if (single != wasSingle) ArrangeCompactGroups(compactGroups!, projection);
        compactWarningOptions!.Visibility = taskbar ? Visibility.Collapsed : Visibility.Visible;
        bool docked = session.Current.DisplayMode != "notch" &&
            (session.Current.IslandPlacement?.Vertical ?? session.Current.Position != "center");
        compactEditor.Update(projection, !taskbar && docked, !taskbar && session.Current.DisplayMode == "notch",
            engine?.LatestSnapshot, session.Current.AccentColor); compactEditor.IsEnabled = !busy && !session.RequiresRestart;
        var components = projection.Components.ToDictionary(value => value.Id);
        // The chosen component, or the first one on the bar, so the inspector always describes something.
        var available = projection.Groups.SelectMany(group => group.Components).Where(id => components.TryGetValue(id, out var item) && item.Available);
        var placedIds = projection.EditorLeading.Concat(projection.EditorTrailing);
        var ids = projection.QuotaIds;
        if (single)
        {
            placedIds = placedIds.Where(id => id is "activity" or "warnings" || id == compactEditor.PrimaryQuota);
            // One Icon has one quota: any quota selection means the one the icon shows now.
            if (compactSelected?.StartsWith("quota:", StringComparison.Ordinal) == true && compactSelected != compactEditor.PrimaryQuota)
                compactSelected = compactEditor.PrimaryQuota;
        }
        string? selected = compactSelected != null && (placedIds.Contains(compactSelected) || available.Contains(compactSelected))
            ? compactSelected : placedIds.FirstOrDefault() ?? available.FirstOrDefault();
        compactSelected = selected;
        compactEditor.SetSelected(selected);
        foreach (var component in projection.Components)
        {
            if (!compactTiles.TryGetValue(component.Id, out var tile)) continue;
            tile.Root.Visibility = component.Available ? Visibility.Visible : Visibility.Collapsed;
            PaintLibraryTile(tile, component.Shown, component.Id == selected, locked: false, available: true, tint: null, "main.library.add_to_bar", "main.library.remove_from_bar");
        }
        var quotaTile = compactTiles["quotaComponent"];
        bool quotaSelected = selected != null && ids.Contains(selected);
        PaintLibraryTile(quotaTile, ids.Length > 0, quotaSelected, false, true, null, "main.library.add_to_bar", "main.library.remove_from_bar");
        // One Icon shows a check for its one quota, like the tiles beside it; Separate Icons counts and keeps adding.
        bool quotaAdded = single && ids.Length > 0;
        PaintLibraryToggle(quotaTile.Toggle!, quotaTile.Label, quotaAdded, false, "main.library.add_to_bar", "main.library.remove_from_bar");
        quotaTile.Toggle!.IsEnabled = !busy && !session.RequiresRestart && (quotaAdded
            || ids.Length < CompactBarSettings.MaximumQuotas && projection.QuotaServices.Any(service => service.Enabled));
        quotaTile.Name.Text = single ? quotaTile.Label : quotaTile.Label + "  " + ids.Length;
        if (!single) AutomationProperties.SetItemStatus(quotaTile.Body, ids.Length.ToString());
        var chosen = selected != null ? components[selected] : null;
        bool placed = chosen?.Shown == true;
        compactInspector!.Visibility = chosen == null ? Visibility.Collapsed : Visibility.Visible;
        if (chosen != null)
        {
            string title = quotaSelected && ids.Length > 1 && !single ? ui.Text("layout.quota_component.numbered").Replace("%ld", (Array.IndexOf(ids, selected) + 1).ToString()) : chosen.Label;
            compactInspectorTitle!.Text = title; AutomationProperties.SetName(compactInspectorTitle, title);
            if (compactInfoButton != null) AutomationProperties.SetName(compactInfoButton, ui.Text("main.info").Replace("%@", chosen.Label, StringComparison.Ordinal));
            if (chosen.Quota is { Rings.Length: > 0 } drawing)
            {
                var ring = compactInspectorIcon!.Child as CompactQuotaGlyph ?? new CompactQuotaGlyph();
                ring.Update(drawing, 20, compactEditor.Numbers(chosen.Id)); compactInspectorIcon.Child = ring;
            }
            else
            {
                var glyph = compactInspectorIcon!.Child as IconGlyph ?? new IconGlyph { Width = 12, Height = 12 };
                glyph.Symbol = chosen.Symbol; glyph.SetResourceReference(IconGlyph.InkProperty, "SettingsAccent");
                compactInspectorIcon.Child = glyph;
            }
            if (compactInspectorPanels["box"] is Border box && box.Child is TextBlock info) info.Text = chosen.Detail;
            compactInspectorToggle!.Content = ui.Text(placed ? "main.collapsed.remove" : "main.collapsed.add");
            compactInspectorToggle.Style = placed ? (Style)FindResource(typeof(Button)) : (Style)FindResource("SettingsProminentButton");
            AutomationProperties.SetName(compactInspectorToggle, chosen.Label + " · " + compactInspectorToggle.Content);
        }
        // A component off the bar keeps its settings to change now; they apply once it is added.
        ShowLibraryNotice(compactNotice!, chosen != null && !placed ? ui.Text("main.library.not_added") : null, locked: false);
        quotaSummary!.Visibility = quotaSelected ? Visibility.Visible : Visibility.Collapsed;
        if (quotaSelected && selected != null) RefreshQuotaCard(projection, selected);
        string? panelId = quotaSelected ? "quotaComponent" : selected;
        foreach (var panel in compactInspectorPanels) if (panel.Key != "box") panel.Value.Visibility = panel.Key == panelId ? Visibility.Visible : Visibility.Collapsed;
        compactChoices["singleTask"].SelectedValue = projection.Settings?.SingleTask ?? "stage";
        // Choices read back from the projection, which has already applied each fallback.
        var choices = projection.Choices;
        compactChoices["multiRing"].SelectedValue = choices.MultiRing; compactChoices["statusShow"].SelectedValue = choices.StatusShow;
        void Pick(string id, string value) { foreach (var segment in compactSegments[id]) segment.Value.IsChecked = segment.Key == value; }
        if (compactIconsDetail != null)
        {
            Pick("icons", single ? "single" : "separate");
            compactIconsDetail.Text = ui.Text(single ? "layout.icons.single_detail" : "windows.taskbar_icons_separate_detail");
        }
        Pick("multiCore", choices.MultiCore); Pick("endMark", choices.EndMark ? "on" : "off"); Pick("statusWidth", choices.StatusWidth);
        Pick("rateMeasure", choices.RateMeasure); Pick("firstOutput", choices.FirstOutput);
        Pick("clockShow", choices.ClockShow);
        Pick("warningStyle", choices.WarningStyle); Pick("warningLimit", choices.WarningLimit == 2 ? "2" : "0");
        // The core's average needs the average ring.
        foreach (var segment in compactSegments["multiCore"].Values) segment.IsEnabled = choices.MultiRing == "average";
    }
}
