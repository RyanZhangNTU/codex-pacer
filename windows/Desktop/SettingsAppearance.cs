using System.Collections.Generic;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;

namespace CodexPacer.Windows;

internal sealed partial class SettingsWindow
{
    private readonly Dictionary<string, RadioButton> surfaceChoices = new(), barSizeChoices = new();
    private TextBlock? surfaceStatus, transparencyMode;
    private FrameworkElement? transparencyRow;
    private void ClearAppearance()
    {
        ClearAppearanceTheme(); surfaceChoices.Clear(); barSizeChoices.Clear();
        surfaceStatus = transparencyMode = null; transparencyRow = null;
    }
    private TextBlock SectionHeader(string key) => SectionTitle(ui.Text(key));
    /// A picture choice, as on the Mac: the art (64 tall, or its own height when NaN), then its name 7 below.
    private RadioButton ArtChoice(string id, string name, string group, UIElement art, bool enabled = true, double artHeight = 64)
    {
        var choice = new RadioButton { Style = (Style)FindResource("SettingsArtChoice"), GroupName = group, IsEnabled = enabled };
        var content = new StackPanel();
        var artHost = new Grid { Height = artHeight }; artHost.Children.Add(art); content.Children.Add(artHost);
        var title = Label(name, 12); title.HorizontalAlignment = HorizontalAlignment.Center; title.Margin = new Thickness(0, 7, 0, 0);
        title.SetBinding(TextBlock.ForegroundProperty, new System.Windows.Data.Binding(nameof(Foreground)) { Source = choice });
        title.SetBinding(TextBlock.FontWeightProperty, new System.Windows.Data.Binding(nameof(FontWeight)) { Source = choice });
        content.Children.Add(title); choice.Content = content; Identify(choice, id, name); return choice;
    }
    private static Grid Pair(UIElement left, UIElement right)
    {
        var grid = new Grid { Margin = new Thickness(14, 14, 14, 14) };
        grid.ColumnDefinitions.Add(new ColumnDefinition()); grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(10) }); grid.ColumnDefinitions.Add(new ColumnDefinition());
        grid.Children.Add(left); Grid.SetColumn(right, 2); grid.Children.Add(right); return grid;
    }
    private void BuildAppearance()
    {
        BuildThemeSection();
        form.Children.Add(ThemeSectionsAvailable && ui.Has("appearance.material") ? SectionTitle(ui.Text("appearance.material")) : SectionHeader("appearance.style"));
        // Opaque materials above, glass below; each describes itself on hover, as the Mac's `.help`.
        var solid = Pair(Material("classic", "settings.classic"), Material("graphite", "settings.graphite"));
        var glass = Pair(Material("liquidGlass", "settings.liquid_glass"), Material("liquidGlassLight", "settings.liquid_glass_light"));
        RadioButton Material(string name, string key)
        {
            var choice = ArtChoice("appearance.style." + name, ui.Text(key), "appearance.styles", StyleSwatch(name));
            surfaceChoices.Add(name, choice); editors.Add(choice);
            if (ui.Has("appearance.material_info." + name)) choice.ToolTip = ui.Text("appearance.material_info." + name);
            choice.Checked += async (_, _) => { if (!synchronizing) await Change(p => p with { IslandAppearance = name }); };
            return choice;
        }
        surfaceStatus = Detail(""); surfaceStatus.Margin = new Thickness(14, 8, 14, 12);
        Identify(surfaceStatus, "appearance.status", ui.Text("appearance.style"));
        var adjust = new Button { Content = ui.Text("appearance.glass_adjust"), VerticalAlignment = VerticalAlignment.Center };
        Identify(adjust, "appearance.transparency.settings", ui.Text("appearance.glass_adjust"));
        adjust.Click += (_, _) => { if (!SettingsPagePolicy.OpenTransparency(systemSettingsLauncher)) ShowIssue("windows.settings.open_system_failed"); };
        var transparencyEnd = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        transparencyMode = Label(ui.Text("appearance.glass_system"), 12.5); transparencyMode.Margin = new Thickness(0, 0, 8, 0); transparencyMode.VerticalAlignment = VerticalAlignment.Center;
        transparencyMode.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary");
        transparencyEnd.Children.Add(transparencyMode); transparencyEnd.Children.Add(adjust);
        transparencyRow = InfoRow(ui.Text("appearance.glass_transparency"), transparencyEnd, ui.Text("windows.appearance.surface_available"), id: "appearance.transparency");
        form.Children.Add(Card(solid, glass, surfaceStatus, transparencyRow));
        // The collapsed bar's size: every length and type size scales together.
        var sizeChoices = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        foreach (string size in DesktopPreferences.BarSizes)
        {
            string text = ui.Text("appearance.bar_size." + size);
            var choice = new RadioButton { Style = (Style)FindResource("SettingsSegmentChoice"), Content = text, GroupName = "appearance.barSize", VerticalAlignment = VerticalAlignment.Center };
            Identify(choice, "appearance.bar_size." + size, text);
            choice.Checked += async (_, _) => { if (!synchronizing) await Change(p => p with { CompactBarSize = size }); };
            barSizeChoices[size] = choice; editors.Add(choice); sizeChoices.Children.Add(choice);
        }
        var sizeTrack = new Border { Child = sizeChoices, Padding = new Thickness(2), CornerRadius = new CornerRadius(8), VerticalAlignment = VerticalAlignment.Center };
        sizeTrack.SetResourceReference(Border.BackgroundProperty, "SettingsFill"); Identify(sizeTrack, "appearance.bar_size", ui.Text("appearance.bar_size"));
        form.Children.Add(Card(InfoRow(ui.Text("appearance.bar_size"), sizeTrack, ui.Text("appearance.bar_size_info"), id: "appearance.bar_size.row")));
        BuildAccentSection();
    }
    private void RefreshAppearance()
    {
        RefreshAppearanceTheme();
        foreach (var item in surfaceChoices) item.Value.IsChecked = item.Key == session.Current.IslandAppearance;
        // Windows has no camera housing to match, so every size is available.
        foreach (var item in barSizeChoices) item.Value.IsChecked = item.Key == session.Current.CompactBarSize;
        RefreshSurfaceStatus();
    }
    private void RefreshSurfaceStatus()
    {
        if (surfaceStatus == null) return;
        var state = appearance.Current;
        var decision = surfaceWindow?.SurfaceDecision ?? BackdropPolicy.Resolve(session.Current.IslandAppearance,
            new(state.Build, state.Transparency, state.HighContrast, state.Available));
        bool glassChosen = session.Current.IslandAppearance is "liquidGlass" or "liquidGlassLight";
        if (transparencyRow != null) transparencyRow.Visibility = glassChosen && state.Build >= 22621 ? Visibility.Visible : Visibility.Collapsed;
        string key = decision.Reason switch
        {
            BackdropReason.Classic => "classic", BackdropReason.Available => "available", BackdropReason.OldSystem => "old_system",
            BackdropReason.TransparencyOff => "transparency_off", BackdropReason.HighContrast => "high_contrast",
            BackdropReason.DeviceLost => "device_lost", _ => "unavailable"
        };
        surfaceStatus.Text = ui.Text("windows.appearance.surface_" + key);
        // Classic and working glass need no note; a fallback explains itself under the pictures.
        surfaceStatus.Visibility = key is "classic" or "available" ? Visibility.Collapsed : Visibility.Visible;
        if (transparencyMode != null) transparencyMode.Text = ui.Text(key == "transparency_off" ? "appearance.glass_reduced" : "appearance.glass_system");
        foreach (string name in new[] { "liquidGlass", "liquidGlassLight" })
        {
            if (!surfaceChoices.TryGetValue(name, out var choice)) continue;
            choice.IsEnabled = !busy && !session.RequiresRestart && state.Build >= 22621;
        }
    }
    private static UIElement StyleSwatch(string material)
    {
        var art = new Grid { Width = 132, Height = 58, Background = MaterialWallpaper(), Clip = new RectangleGeometry(new Rect(0, 0, 132, 58), 7, 7), HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
        var capsule = new Grid { Width = 86, Height = 22 };
        (Brush Fill, Brush Edge, double Width) look = material switch
        {
            "liquidGlass" => (new SolidColorBrush(Color.FromArgb(77, 0, 0, 0)), new SolidColorBrush(Color.FromArgb(102, 255, 255, 255)), 0.5),
            "liquidGlassLight" => (new SolidColorBrush(Color.FromArgb(214, 248, 248, 250)), new SolidColorBrush(Color.FromArgb(31, 0, 0, 0)), 0.75),
            "graphite" => (new SolidColorBrush(Color.FromRgb(0x16, 0x17, 0x1B)), new SolidColorBrush(Color.FromRgb(0x30, 0x33, 0x3A)), 1),
            _ => (Brushes.Black, new SolidColorBrush(Color.FromArgb(38, 255, 255, 255)), 0.75)
        };
        capsule.Children.Add(new Border { CornerRadius = new CornerRadius(11), Background = look.Fill, BorderThickness = new Thickness(look.Width), BorderBrush = look.Edge });
        var mark = material == "liquidGlassLight" ? Color.FromArgb(191, 29, 29, 31) : Color.FromArgb(191, 255, 255, 255);
        capsule.Children.Add(new Border { Width = 20, Height = 4, CornerRadius = new CornerRadius(2), Background = new SolidColorBrush(mark), HorizontalAlignment = HorizontalAlignment.Left, Margin = new Thickness(9, 0, 0, 0) });
        // The ring takes Codex's color, which follows the accent, in the swatch's own tone.
        var ring = new System.Windows.Shapes.Ellipse { Width = 10, Height = 10, StrokeThickness = 2, HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 0, 9, 0) };
        ring.Stroke = PacerPalette.CodexShade(material == "liquidGlassLight"); capsule.Children.Add(ring);
        art.Children.Add(capsule); return art;
    }
    /// A soft desktop so translucency has something to show through, as on the Mac.
    private static Brush MaterialWallpaper()
    {
        var group = new DrawingGroup(); var bounds = new RectangleGeometry(new Rect(0, 0, 1, 1));
        group.Children.Add(new GeometryDrawing(new LinearGradientBrush(new GradientStopCollection
        { new(Color.FromRgb(61, 77, 120), 0), new(Color.FromRgb(115, 97, 143), 0.5), new(Color.FromRgb(219, 148, 120), 1) }, new Point(0, 0), new Point(1, 1)), null, bounds));
        group.Children.Add(new GeometryDrawing(new RadialGradientBrush(Color.FromArgb(150, 250, 199, 140), Color.FromArgb(0, 250, 199, 140))
        { Center = new Point(1.25, 0.95), GradientOrigin = new Point(1.25, 0.95), RadiusX = 0.75, RadiusY = 1.6 }, null, bounds));
        group.Children.Add(new GeometryDrawing(new RadialGradientBrush(Color.FromArgb(150, 77, 140, 191), Color.FromArgb(0, 77, 140, 191))
        { Center = new Point(-0.4, 0.6), GradientOrigin = new Point(-0.4, 0.6), RadiusX = 0.85, RadiusY = 1.8 }, null, bounds));
        var brush = new DrawingBrush(group) { Stretch = Stretch.Fill }; brush.Freeze(); return brush;
    }
}
