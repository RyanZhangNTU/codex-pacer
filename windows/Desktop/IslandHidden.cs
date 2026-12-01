using System;
using System.Linq;
using System.Windows;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;

namespace CodexPacer.Windows;

public partial class IslandWindow
{
    private bool hidesWhenAttached, hiddenHoverFeedback;
    private readonly DispatcherTimer hiddenDwell = new() { Interval = TimeSpan.FromMilliseconds(400) };
    internal bool ShowsHiddenIsland => !ShowingAlert && layout.Attached && hidesWhenAttached && !expanded && !pinned && move?.Active != true;

    // Core counts running groups and marks the panel's top-level unread endings. Its expiry
    // snapshot removes an ending even if there has been no other activity.
    private bool UpdateCollapsedVisibility()
    {
        string mode = compactPreferences.IslandHideMode;
        bool hide = mode switch
        {
            "always" => true,
            "idle" => (latest?.RunningCount ?? 0) == 0 && latest?.Presentation?.Rows.Any(row => row.Unread) != true,
            _ => false
        };
        if (hide && latest is { } snapshot && (snapshot.Requests.Count > 0 || snapshot.WaitingCount > 0
            || snapshot.Tasks.Any(task => task.Phase == "waitingForInput")))
            hide = false;
        if (hidesWhenAttached == hide) return false;
        hidesWhenAttached = hide;
        // If a request reveals the bar under the pointer, its opening deadline still stands.
        hiddenHoverFeedback = false;
        return true;
    }

    private static MotionBounds HiddenBounds(MotionBounds bar, bool feedback)
    {
        double width = feedback ? 52 : 44;
        return new(bar.X + (bar.Width - width) / 2, bar.Y, width, feedback ? 6 : 4.5);
    }

    private bool CancelHiddenHover()
    {
        hiddenDwell.Stop();
        bool changed = hiddenHoverFeedback;
        hiddenHoverFeedback = false;
        return changed;
    }

    private void HiddenDwellElapsed(object? sender, EventArgs e)
    {
        CancelHiddenHover();
        if (IsVisible && !presentationStopped && !updateInputSuspended && move == null && compactPreferences.IslandExpandMode == "hover")
            SetExpanded(true);
    }

    private void OnHiddenPointerButton(object sender, MouseButtonEventArgs e)
    {
        // Swallow both halves before Button can capture, focus or raise Click. UIA Invoke still calls Click.
        if (compactPreferences.IslandExpandMode == "hover") e.Handled = true;
    }

    private void OnHiddenAction(object sender, RoutedEventArgs e)
    {
        if (ShowsHiddenIsland && IsVisible && !presentationStopped && !updateInputSuspended) BarClicked();
    }

    private static readonly Lazy<Color> LightHandle = new(() => SecondaryText(false));
    private static readonly Lazy<Color> DarkHandle = new(() => SecondaryText(true));
    private static Color SecondaryText(bool dark)
    {
        // Resolve the Windows Fluent text color on its own theme background so the desktop
        // wallpaper and the user's island material cannot change the resting gray.
        string theme = dark ? "Dark" : "Light";
        var colors = new ResourceDictionary { Source = new Uri($"/PresentationFramework.Fluent;component/Resources/Theme/{theme}.xaml", UriKind.Relative) };
        var ink = (Color)colors["TextFillColorSecondary"];
        var background = (Color)colors["SolidBackgroundFillColorBase"];
        byte Blend(byte channel, byte under) => (byte)Math.Round(under + (channel - under) * (ink.A / 255.0));
        return Color.FromRgb(Blend(ink.R, background.R), Blend(ink.G, background.G), Blend(ink.B, background.B));
    }

    private void PaintHandle(MotionFrame frame)
    {
        double surface = frame.Alert.HasAlert ? frame.Alert.SurfaceOpacity : 1;
        HandleFill.Opacity = frame.HandleOpacity * surface;
        Rim.Opacity = RimHighlight.Opacity = (1 - frame.HandleOpacity) * surface;
        if (frame.HandleOpacity == 0) return;
        var system = appearance.Current;
        Color color = system.HighContrast ? system.Colors.Text : (system.Dark ? DarkHandle : LightHandle).Value;
        byte Brighten(byte channel) => (byte)Math.Min(255, Math.Round(channel + 255 * 0.15 * Math.Clamp(frame.Feedback, 0, 1)));
        var ink = Color.FromRgb(Brighten(color.R), Brighten(color.G), Brighten(color.B));
        if (HandleFill.Fill is not SolidColorBrush brush || brush.Color != ink) HandleFill.Fill = DesktopAppearance.Ink(ink);
    }
}
