using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;

namespace CodexPacer.Windows;

/// The desktop preview uses the same components as the island or the notification area.
/// Both select components for the inspector. Only the island supports dragging.
internal sealed class CompactLayoutEditorView : Grid
{
    private const double BarHeight = 34, MenuBarHeight = 24, DeskHeight = 122;
    private readonly UiText ui;
    private readonly Func<CompactEdit, Task> edit;
    private readonly ResourceDictionary resources;
    private readonly Border desk;
    private readonly Border? bar, systemArea;
    private readonly Grid? taskbarStrip;
    private readonly StackPanel? tray;
    private string[] trayQuotas = [];
    private const string PrimaryHandle = "primary";
    private string? primaryQuota;
    private (CompactProjection Projection, EngineHeader? Header, TaskbarInk Ink)? trayState;
    private bool taskbarLight;
    private readonly Dictionary<string, StackPanel> lanes = new();
    private readonly Dictionary<string, ChipHandle> chips = new();
    private readonly TextBlock stripHelp;
    private readonly Canvas overlay = new() { IsHitTestVisible = false };
    private CompactProjection? data;
    private string signature = "";
    private string? selected, hovered, pressed, dragged;
    private Point origin;
    private FrameworkElement? handle;
    private Border? ghost;
    /// Clicking a component or pressing Enter or Space selects it for the inspector.
    internal event Action<string>? ComponentSelected;

    internal CompactLayoutEditorView(UiText ui, ResourceDictionary resources, Func<CompactEdit, Task> edit, bool taskbar = false)
    {
        this.ui = ui; this.resources = resources; this.edit = edit;
        var content = new StackPanel(); Children.Add(content);
        var scene = new Grid { Height = DeskHeight, Background = Wallpaper() };
        if (taskbar)
        {
            taskbarLight = TaskbarInk.SystemLight();
            tray = new TrayPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Right,
                Margin = new Thickness(6, 4, 6, 4) };
            AutomationProperties.SetName(tray, ui.Text("windows.taskbar"));
            var overflow = new ScrollViewer { Content = tray, HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
                VerticalScrollBarVisibility = ScrollBarVisibility.Disabled, Focusable = false };
            taskbarStrip = new Grid { VerticalAlignment = VerticalAlignment.Bottom };
            taskbarStrip.ColumnDefinitions.Add(new ColumnDefinition()); taskbarStrip.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            taskbarStrip.Children.Add(overflow);
            systemArea = new Border { VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(2, 0, 14, 0), IsHitTestVisible = false };
            SetColumn(systemArea, 1); taskbarStrip.Children.Add(systemArea);
            scene.Children.Add(taskbarStrip);
            Loaded += (_, _) => { Microsoft.Win32.SystemEvents.UserPreferenceChanged += TaskbarThemeChanged; RefreshTaskbarTheme(); };
            Unloaded += (_, _) => Microsoft.Win32.SystemEvents.UserPreferenceChanged -= TaskbarThemeChanged;
        }
        else
        {
            scene.Children.Add(new Border { Height = MenuBarHeight, VerticalAlignment = VerticalAlignment.Top, Background = new SolidColorBrush(Color.FromArgb(56, 0, 0, 0)) });
            var barGrid = new Grid();
            var cameraGap = new Border { Width = 18 };
            for (int index = 0; index < 3; index++) barGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            foreach (string lane in new[] { "leading", "trailing" })
            {
                var stack = new StackPanel { Orientation = Orientation.Horizontal, MinWidth = 64, MinHeight = BarHeight, Background = Brushes.Transparent,
                    HorizontalAlignment = lane == "leading" ? HorizontalAlignment.Left : HorizontalAlignment.Right };
                Identify(stack, "compact.lane." + lane, ui.Text("layout.lane." + lane)); lanes[lane] = stack;
                var host = new Grid { MinWidth = 64 }; host.Children.Add(stack);
                Grid.SetColumn(host, lane == "leading" ? 0 : 2); barGrid.Children.Add(host);
            }
            Grid.SetColumn(cameraGap, 1); barGrid.Children.Add(cameraGap);
            bar = new Border { Child = barGrid, Height = BarHeight, Padding = new Thickness(10, 0, 10, 0), Background = PacerPalette.Surface, VerticalAlignment = VerticalAlignment.Top,
                HorizontalAlignment = HorizontalAlignment.Center };
            // A wide bar shrinks to the page rather than overflowing it.
            scene.Children.Add(new Viewbox { Child = bar, Stretch = Stretch.Uniform, StretchDirection = StretchDirection.DownOnly, VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(10, 0, 10, 0) });
        }
        desk = new Border { Child = scene, CornerRadius = new CornerRadius(12), BorderThickness = new Thickness(1), ClipToBounds = true };
        desk.SetResourceReference(Border.BorderBrushProperty, "SettingsCardBorder");
        desk.SizeChanged += (_, e) => scene.Clip = new RectangleGeometry(new Rect(e.NewSize), 11, 11);
        content.Children.Add(desk);
        stripHelp = new TextBlock { Text = ui.Text("layout.strip_help"), FontSize = 11.5, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 10, 0, 0), Visibility = Visibility.Collapsed };
        stripHelp.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary"); content.Children.Add(stripHelp);
        Children.Add(overlay);
        PreviewKeyDown += (_, e) => { if (e.Key == Key.Escape && (pressed != null || dragged != null)) { CancelGesture(); e.Handled = true; } };
        IsEnabledChanged += (_, _) => { if (!IsEnabled) CancelGesture(); };
        Unloaded += (_, _) => CancelGesture();
    }
    private T Resource<T>(string name) => (T)resources[name];

    internal AlternatingQuotaText? Numbers(string id) => chips.TryGetValue(id, out var chip) ? (chip.Child as CompactQuotaView)?.Numbers : null;

    internal void SetSelected(string? id) { selected = id; Paint(); }

    internal void Update(CompactProjection value, bool docked, bool attached = false, EngineSnapshot? snapshot = null, string accent = "multicolor")
    {
        if (tray != null)
        {
            UpdateTray(value, snapshot?.Presentation?.Header, accent);
            Paint();
            return;
        }
        data = value;
        if (bar != null)
        {
            bar.CornerRadius = attached ? new CornerRadius(0, 0, 14, 14) : new CornerRadius(BarHeight / 2);
            bar.Margin = new Thickness(0, attached ? 0 : MenuBarHeight + 10, 0, 0);
            stripHelp.Visibility = docked ? Visibility.Visible : Visibility.Collapsed;
        }
        foreach (string lane in lanes.Keys)
        {
            string title = ui.Text(docked ? lane == "trailing" ? "layout.lane.strip_bottom" : "layout.lane.strip_top" : "layout.lane." + lane);
            AutomationProperties.SetName(lanes[lane], title);
        }
        string? focus = null;
        string next = string.Join(",", value.EditorLeading) + ":" + string.Join(",", value.EditorTrailing);
        if (next != signature)
        {
            focus = (Keyboard.FocusedElement as FrameworkElement)?.Tag as string;
            CancelGesture(); signature = next;
            foreach (var chip in chips.Values) PageAccessibility.Retire(chip);
            chips.Clear();
            foreach (var lane in lanes) FillRow(lane.Value, lane.Key == "trailing" ? value.EditorTrailing : value.EditorLeading);

            void FillRow(StackPanel row, IEnumerable<string> ids)
            {
                row.Children.Clear();
                foreach (string id in ids)
                {
                    var chip = Chip(value.Components.Single(item => item.Id == id));
                    chip.Margin = new Thickness(row.Children.Count == 0 ? 0 : attached ? 4 : 6, 0, 0, 0);
                    chips[id] = chip; row.Children.Add(chip);
                }
                if (row.Children.Count == 0) row.Children.Add(DropHere());
            }
        }
        if (focus != null && chips.TryGetValue(focus, out var restore)) restore.Focus();
        foreach (var chip in chips)
            if (value.Components.FirstOrDefault(item => item.Id == chip.Key) is { } component) Fill(chip.Value, component, value, snapshot);
        Paint();
    }

    private string HandleId(string id) => tray != null && (id == primaryQuota
        || (id is "activity" or "warnings" && data != null && (data.EditorLeading.Contains(id) || data.EditorTrailing.Contains(id)))) ? PrimaryHandle : id;

    private void TaskbarThemeChanged(object sender, Microsoft.Win32.UserPreferenceChangedEventArgs e) =>
        _ = Dispatcher.InvokeAsync(() => { if (IsLoaded) RefreshTaskbarTheme(); });

    private void RefreshTaskbarTheme()
    {
        taskbarLight = TaskbarInk.SystemLight();
        if (trayState is { } shown && shown.Ink.Light != taskbarLight)
        {
            UpdateTray(shown.Projection, shown.Header, shown.Ink.Accent);
            Paint();
        }
    }

    private void UpdateTray(CompactProjection value, EngineHeader? header, string accent)
    {
        if (tray == null) return;
        var ink = new TaskbarInk(taskbarLight, accent);
        if (trayState is { } shown && ReferenceEquals(shown.Projection, value) && shown.Header == header && shown.Ink == ink) return;
        if (trayState?.Ink.Light != ink.Light)
        {
            taskbarStrip!.Background = ink.Background;
            systemArea!.Child = SystemIcons(ink);
        }
        bool warning = value.Components.Any(component => component.Id == "warnings" && component.Visible);
        var icons = TaskbarLayout.Icons(value.Settings, header, warning, value.VisibleQuotaIds, out var nextPrimaryQuota);
        bool separate = value.Settings?.SeparateIcons == true;
        string next = string.Join(",", value.EditorLeading) + ":" + string.Join(",", value.EditorTrailing) + ":" + separate + ":" + nextPrimaryQuota;
        string? focus = null;
        // Keep the buttons and any open menu when only a live face changes.
        if (next != signature)
        {
            if (Keyboard.FocusedElement is ChipHandle { Tag: string id } focused && chips.ContainsValue(focused))
                focus = selected != null && HandleId(selected) == HandleId(id) ? selected : id;
            foreach (var chip in chips.Values) PageAccessibility.Retire(chip);
            chips.Clear(); tray.Children.Clear(); hovered = null;
            signature = next; trayQuotas = value.QuotaIds; primaryQuota = nextPrimaryQuota;
        }
        data = value;
        trayState = (value, header, ink);
        string primaryId = value.EditorLeading.Contains("activity") || value.EditorTrailing.Contains("activity")
            ? "activity" : primaryQuota ?? "warnings";
        foreach (var icon in icons) AddIcon(icon);
        if (!separate)
            foreach (string id in trayQuotas)
                if (id != primaryQuota) AddIcon(new(0, TaskbarFaceKind.Quota, id));
        if (focus != null && chips.TryGetValue(HandleId(focus), out var restore)) restore.Focus();

        void AddIcon(TaskbarIcon icon)
        {
            bool primary = icon.Uid == TaskbarLayout.PrimaryUid;
            string key = primary ? PrimaryHandle : icon.ComponentId!;
            if (!chips.TryGetValue(key, out var chip))
            {
                string id = primary ? primaryId : key;
                chip = Chip(value.Components.Single(component => component.Id == id), primary);
                chips.Add(key, chip); tray.Children.Add(chip);
            }
            chip.Child = TaskbarIconFace.Create(icon, value, header, ink, 2 * TaskbarIconFace.LogicalSize);
        }
    }

    private StackPanel SystemIcons(TaskbarInk ink)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal };
        void Glyph(string path) => row.Children.Add(new System.Windows.Shapes.Path
        {
            Data = Geometry.Parse(path), Stroke = ink.Neutral, StrokeThickness = 1.5, StrokeLineJoin = PenLineJoin.Round,
            StrokeStartLineCap = PenLineCap.Round, StrokeEndLineCap = PenLineCap.Round,
            Width = 18, Height = 18, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 8, 0)
        });
        Glyph("M1,6 Q9,-1 17,6 M4,9 Q9,4.5 14,9 M7,12 Q9,10 11,12 M9,15 h0.1");
        Glyph("M1,7 H4 L8,3 V15 L4,11 H1 Z M11,6 Q14,9 11,12 M14,3 Q20,9 14,15");
        var culture = CultureInfo.GetCultureInfo(ui.Language == "zh-Hans" ? "zh-CN" : "en-US");
        var sample = new DateTime(2026, 10, 15, 14, 36, 0);
        row.Children.Add(new TextBlock { Text = sample.ToString("t", culture) + "\n" + sample.ToString("d", culture),
            TextAlignment = TextAlignment.Right, FontFamily = new FontFamily("Segoe UI"), FontSize = 11.5, Foreground = ink.Neutral,
            Margin = new Thickness(4, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center });
        return row;
    }

    /// A side with nothing on it: a dashed "Drop here", as on the Mac.
    private Border DropHere()
    {
        var label = new TextBlock { Text = ui.Text("layout.drop_here"), FontSize = 10.5, Foreground = PacerPalette.Overlay(115), VerticalAlignment = VerticalAlignment.Center };
        var dashed = new System.Windows.Shapes.Rectangle { RadiusX = 7, RadiusY = 7, StrokeThickness = 1, StrokeDashArray = [3, 3], Stroke = PacerPalette.Overlay(64) };
        var grid = new Grid { Height = 24, VerticalAlignment = VerticalAlignment.Center }; grid.Children.Add(dashed);
        label.Margin = new Thickness(8, 0, 8, 0); grid.Children.Add(label);
        return new Border { Child = grid, VerticalAlignment = VerticalAlignment.Center };
    }

    private ChipHandle Chip(CompactComponent value, bool primary = false)
    {
        var chip = new ChipHandle { Focusable = true, Tag = value.Id, Background = Brushes.Transparent, CornerRadius = new CornerRadius(7), Padding = new Thickness(5, 0, 5, 0),
            BorderThickness = new Thickness(1.5), BorderBrush = Brushes.Transparent, Height = 28, VerticalAlignment = VerticalAlignment.Center, Cursor = Cursors.Hand };
        if (tray != null)
        {
            chip.Width = chip.Height = 2 * TaskbarIconFace.LogicalSize + 8;
            chip.Padding = new Thickness(0); chip.Margin = new Thickness(1, 0, 1, 0);
            int index = Array.IndexOf(trayQuotas, value.Id);
            string label = index >= 0 && trayQuotas.Length > 1
                ? ui.Text("layout.quota_component.numbered").Replace("%ld", (index + 1).ToString()) : value.Label;
            Identify(chip, primary ? "compact.tray.primary" : "compact.tray." + value.Id, label); chip.ToolTip = label;
            chip.MouseLeftButtonDown += (_, e) => { chip.Focus(); chip.Invoked?.Invoke(); e.Handled = true; };
        }
        else
        {
            Identify(chip, "compact.chip." + value.Id, value.Label); AutomationProperties.SetHelpText(chip, value.Detail);
            EnableDrag(chip, value.Id);
        }
        chip.Invoked = () => { if (IsEnabled && chip.IsVisible) ComponentSelected?.Invoke(value.Id); };
        chip.GotKeyboardFocus += (_, _) => Paint(); chip.LostKeyboardFocus += (_, _) => Paint();
        string handleId = primary ? PrimaryHandle : value.Id;
        chip.MouseEnter += (_, _) => { hovered = handleId; Paint(); };
        chip.MouseLeave += (_, _) => { if (hovered == handleId) hovered = null; Paint(); };
        chip.KeyDown += async (_, e) =>
        {
            if (!IsEnabled || !chip.IsVisible) return;
            if (e.Key is Key.Enter or Key.Space) { e.Handled = true; ComponentSelected?.Invoke(value.Id); return; }
            if (primary) return;
            if (e.Key is Key.Left or Key.Right) { e.Handled = true; await MoveRelative(value.Id, e.Key == Key.Left ? -1 : 1); return; }
            if (e.Key is Key.Delete or Key.Back) { e.Handled = true; await edit(new("hide", value.Id)); }
        };
        if (primary) return chip;
        var menu = new ContextMenu();
        foreach (var (key, action) in new[] { ("layout.move_left", new CompactEdit("move", value.Id, "leading")), ("layout.move_right", new CompactEdit("move", value.Id, "trailing")),
            ("layout.earlier", new CompactEdit("shift", value.Id, Offset: -1)), ("layout.later", new CompactEdit("shift", value.Id, Offset: 1)), ("main.collapsed.remove", new CompactEdit("hide", value.Id)) })
        {
            if (tray != null && action.Lane != null) continue;
            if (key == "main.collapsed.remove") menu.Items.Add(new Separator());
            var item = new MenuItem { Header = ui.Text(key) };
            item.Click += async (_, _) =>
            {
                if (!IsEnabled || !chip.IsVisible) return;
                if (action.Offset is int offset) await MoveRelative(value.Id, offset); else await Apply(action, value.Id);
            };
            menu.Items.Add(item);
        }
        chip.ContextMenu = menu; return chip;
    }

    private void EnableDrag(ChipHandle chip, string id)
    {
        chip.MouseLeftButtonDown += (_, e) => { if (!BeginPointer(id, e.GetPosition(this))) return; chip.Focus(); handle = chip; chip.CaptureMouse(); e.Handled = true; };
        chip.MouseMove += (_, e) => MovePointer(e.GetPosition(this), Mouse.LeftButton == MouseButtonState.Pressed);
        chip.MouseLeftButtonUp += async (_, e) =>
        {
            if (pressed != id) return;
            e.Handled = true; await EndPointer(e.GetPosition(this));
        };
        chip.LostMouseCapture += (_, _) => CancelGesture();
    }

    /// The component as the island draws it, or its symbol and short name, faint, when it has nothing to show now.
    private void Fill(ChipHandle chip, CompactComponent value, CompactProjection projection, EngineSnapshot? snapshot)
    {
        UIElement? live = null;
        if (value.Visible && value.Quota != null)
        {
            var quota = chip.Child as CompactQuotaView ?? new CompactQuotaView(false);
            quota.Update(value, CompactMetrics.Standard, SystemParameters.ClientAreaAnimation);
            live = quota;
        }
        else if (value.Visible) live = LiveComponent(value, projection, snapshot);
        if (live is FrameworkElement element) { element.IsHitTestVisible = false; element.VerticalAlignment = VerticalAlignment.Center; }
        chip.Child = live ?? FaintLabel(value);
        chip.ToolTip = live != null ? value.Label : ui.Has("main.collapsed.nothing_now") ? ui.Text("main.collapsed.nothing_now").Replace("%@", value.Label, StringComparison.Ordinal) : value.Label;
    }
    private static UIElement FaintLabel(CompactComponent value)
    {
        var faint = PacerPalette.Overlay(128);
        var label = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        label.Children.Add(new IconGlyph { Symbol = value.Symbol, Width = 9.5, Height = 9.5, Ink = faint, Margin = new Thickness(0, 0, 4, 0), VerticalAlignment = VerticalAlignment.Center });
        label.Children.Add(new TextBlock { Text = value.ShortLabel, FontSize = 11, FontWeight = FontWeights.Medium, Foreground = faint, VerticalAlignment = VerticalAlignment.Center });
        return label;
    }
    /// The island's own component for this slot, filled from the same projection
    /// and snapshot, at the standard bar size so every choice previews in place.
    private static UIElement? LiveComponent(CompactComponent value, CompactProjection projection, EngineSnapshot? snapshot)
    {
        var sizes = CompactMetrics.Standard; var choices = projection.Choices;
        switch (value.Id)
        {
            case "activity":
                if (snapshot?.Presentation?.Header is not EngineHeader header) return null;
                if (projection.SingleTaskCount && header.ActiveCount == 1) header = header with { CoreSymbol = null };
                var badge = new ActivityBadge(); badge.SetSize(sizes.Badge);
                badge.Update(header, false, new BadgeOptions(projection.SingleTaskPercent == true, choices.MultiRing, choices.MultiCore, choices.EndMark)); return badge;
            case "status":
                var status = new CompactStatusText(); status.Update(value.Text, value.Tone, value.MaxWidth ?? 108, sizes.Status, false); return status;
            case "tps":
                var rate = new CompactValueView(false);
                rate.Update(value.Text, value.Unit, snapshot?.RateIsFresh == true ? PacerPalette.Primary : PacerPalette.Secondary, sizes);
                return rate;
            case "firstOutput":
                var first = new CompactValueView(false, CompactInk.Stopwatch, 11, 12); first.Update(value.Text, value.Unit, PacerPalette.Primary, sizes); return first;
            case "warnings":
                var warnings = new CompactWarningsView(); warnings.Update(snapshot?.CompactWarnings, choices.WarningStyle, choices.WarningLimit, sizes.Warning); return warnings;
            case "priceClock": var clock = new DeepSeekPriceClock { Compact = true, Width = sizes.Gauge, Height = sizes.Gauge }; clock.Update(snapshot?.Wallet); return clock;
            default: return null;
        }
    }

    /// Selection uses an accent wash. Focus and selection both get the accent outline.
    private void Paint()
    {
        var accent = TryFindResource("SettingsAccent") as SolidColorBrush ?? new SolidColorBrush(Color.FromRgb(0, 122, 255));
        string? selectedHandle = selected == null ? null : HandleId(selected);
        foreach (var chip in chips)
        {
            bool isSelected = chip.Key == selectedHandle;
            chip.Value.Background = isSelected ? new SolidColorBrush(Color.FromArgb(77, accent.Color.R, accent.Color.G, accent.Color.B))
                : chip.Key == hovered ? trayState?.Ink.Track ?? PacerPalette.Overlay(26) : Brushes.Transparent;
            chip.Value.BorderBrush = isSelected || chip.Value.IsKeyboardFocused ? accent : Brushes.Transparent;
            bool placeholder = tray != null && chip.Key != PrimaryHandle && data?.Settings?.SeparateIcons != true;
            chip.Value.Opacity = chip.Key == dragged ? .35 : placeholder ? .4 : 1;
        }
        if (dragged != null) { desk.BorderBrush = new SolidColorBrush(Color.FromArgb(153, accent.Color.R, accent.Color.G, accent.Color.B)); desk.BorderThickness = new Thickness(1.5); }
        else { desk.SetResourceReference(Border.BorderBrushProperty, "SettingsCardBorder"); desk.BorderThickness = new Thickness(1); }
    }

    private async Task Apply(CompactEdit action, string focus)
    {
        await edit(action);
        if (IsVisible && IsEnabled && chips.TryGetValue(HandleId(focus), out var chip)) chip.Focus();
    }
    private Task MoveRelative(string id, int offset)
    {
        if (tray == null) return Apply(new("shift", id, Offset: offset), id);
        // Step over quotas only, then anchor the edit in the neighbor's original lane.
        int index = Array.IndexOf(trayQuotas, id), neighbor = index + offset;
        if (data == null || index < 0 || neighbor < 0 || neighbor >= trayQuotas.Length) return Task.CompletedTask;
        string target = trayQuotas[neighbor];
        bool leading = data.EditorLeading.Contains(target);
        var lane = leading ? data.EditorLeading : data.EditorTrailing;
        string? before = offset < 0 ? target : lane.ElementAtOrDefault(Array.IndexOf(lane, target) + 1);
        return Apply(new("move", id, leading ? "leading" : "trailing", before), id);
    }
    internal bool BeginPointer(string component, Point point)
    {
        if (tray != null || !IsEnabled || !IsVisible || !chips.ContainsKey(component) || !Finite(point)) return false;
        CancelGesture(); pressed = component; origin = point; return true;
    }
    internal async Task EndPointer(Point point)
    {
        string? id = dragged, clicked = pressed; CancelGesture();
        if (id == null && clicked != null) { ComponentSelected?.Invoke(clicked); return; }
        if (id != null && IsEnabled && IsVisible && Finite(point) && DropAt(point) is var drop && drop.Lane != null)
            await Apply(new("move", id, drop.Lane, drop.Before), id);
    }
    internal void MovePointer(Point point, bool leftPressed)
    {
        if (pressed == null || !leftPressed) return;
        if (!Finite(point)) { CancelGesture(); return; }
        if (dragged == null && (point - origin).Length < 5) return;
        if (dragged == null && data != null)
        {
            // Dragging selects the component too, as on the Mac.
            dragged = pressed; ComponentSelected?.Invoke(dragged);
            var item = data.Components.Single(value => value.Id == dragged);
            var label = new StackPanel { Orientation = Orientation.Horizontal };
            label.Children.Add(new IconGlyph { Symbol = item.Symbol, Width = 10, Height = 10, Ink = Brushes.White, Margin = new Thickness(0, 0, 5, 0), VerticalAlignment = VerticalAlignment.Center });
            label.Children.Add(new TextBlock { Text = item.ShortLabel, FontSize = 11, FontWeight = FontWeights.Medium, Foreground = Brushes.White });
            ghost = new Border { Child = label, CornerRadius = new CornerRadius(12), Padding = new Thickness(9, 5, 9, 5) }; ghost.SetResourceReference(Border.BackgroundProperty, "SettingsAccent"); overlay.Children.Add(ghost);
            Paint();
        }
        if (ghost != null) { ghost.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity)); Canvas.SetLeft(ghost, point.X - ghost.DesiredSize.Width / 2); Canvas.SetTop(ghost, point.Y - ghost.DesiredSize.Height / 2); }
    }
    private static bool Finite(Point point) => double.IsFinite(point.X) && double.IsFinite(point.Y);
    /// A drop lands in the side nearest the pointer, before the first component whose middle lies to its right, or at the end of that side.
    private (string? Lane, string? Before) DropAt(Point point)
    {
        static double Distance(Point point, Rect box)
        {
            double dx = Math.Max(Math.Max(box.Left - point.X, 0), point.X - box.Right), dy = Math.Max(Math.Max(box.Top - point.Y, 0), point.Y - box.Bottom);
            return dx * dx + dy * dy;
        }
        var lane = lanes.OrderBy(item => Distance(point, Bounds(item.Value))).FirstOrDefault();
        if (lane.Value == null) return (null, null);
        string? before = chips.Where(pair => lane.Value.Children.Contains(pair.Value)).Select(pair => (Id: pair.Key, Box: Bounds(pair.Value)))
            .OrderBy(item => item.Box.Left + item.Box.Width / 2).FirstOrDefault(item => point.X < item.Box.Left + item.Box.Width / 2).Id;
        return (lane.Key, before);
    }
    private Rect Bounds(FrameworkElement element) => element.TransformToAncestor(this).TransformBounds(new Rect(element.RenderSize));
    internal void CancelGesture()
    {
        pressed = dragged = null; overlay.Children.Clear(); ghost = null;
        var captured = handle; handle = null; if (captured?.IsMouseCaptured == true) captured.ReleaseMouseCapture();
        Paint();
    }

    /// The Mac's soft desktop: blue to violet to peach with two glows.
    private static Brush Wallpaper()
    {
        var group = new DrawingGroup(); var bounds = new RectangleGeometry(new Rect(0, 0, 1, 1));
        group.Children.Add(new GeometryDrawing(new LinearGradientBrush(new GradientStopCollection
        { new(Color.FromRgb(61, 77, 120), 0), new(Color.FromRgb(115, 97, 143), 0.5), new(Color.FromRgb(219, 148, 120), 1) }, new Point(0, 0), new Point(1, 1)), null, bounds));
        group.Children.Add(new GeometryDrawing(new RadialGradientBrush(Color.FromArgb(150, 250, 199, 140), Color.FromArgb(0, 250, 199, 140))
        { Center = new Point(0.72, 0.62), GradientOrigin = new Point(0.72, 0.62), RadiusX = 0.25, RadiusY = 0.7 }, null, bounds));
        group.Children.Add(new GeometryDrawing(new RadialGradientBrush(Color.FromArgb(150, 77, 140, 191), Color.FromArgb(0, 77, 140, 191))
        { Center = new Point(0.25, 0.55), GradientOrigin = new Point(0.25, 0.55), RadiusX = 0.25, RadiusY = 0.75 }, null, bounds));
        var brush = new DrawingBrush(group) { Stretch = Stretch.Fill }; brush.Freeze(); return brush;
    }
    private static void Identify(DependencyObject element, string id, string name) { AutomationProperties.SetAutomationId(element, id); AutomationProperties.SetName(element, name); }
    private sealed class TrayPanel : StackPanel
    {
        protected override AutomationPeer OnCreateAutomationPeer() => new Peer(this);
        private sealed class Peer(TrayPanel owner) : FrameworkElementAutomationPeer(owner)
        {
            protected override string GetClassNameCore() => nameof(TrayPanel);
            protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Group;
            protected override bool IsControlElementCore() => true;
        }
    }
    /// A component on the preview bar; invoking it selects it, as the Mac's accessibility action does.
    private sealed class ChipHandle : Border
    {
        internal Action? Invoked;
        protected override AutomationPeer OnCreateAutomationPeer() => new Peer(this);
        private sealed class Peer(ChipHandle owner) : FrameworkElementAutomationPeer(owner), System.Windows.Automation.Provider.IInvokeProvider
        {
            protected override string GetClassNameCore() => "PacerCompactChip";
            protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Button;
            protected override List<AutomationPeer>? GetChildrenCore() => null;
            protected override bool IsKeyboardFocusableCore() => true;
            public override object? GetPattern(PatternInterface pattern) => pattern == PatternInterface.Invoke ? this : base.GetPattern(pattern);
            public void Invoke()
            {
                if (!owner.IsEnabled) throw new ElementNotEnabledException();
                owner.Invoked?.Invoke();
            }
        }
    }
}
