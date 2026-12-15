using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Shapes;
using Microsoft.Win32;

namespace CodexPacer.Windows;

internal sealed record TaskbarInk(bool Light, string Accent)
{
    internal Brush Background => Light ? LightBackground : DarkBackground;
    internal Brush Neutral => Light ? LightNeutral : Brushes.White;
    internal Brush Track => Light ? LightTrack : DarkTrack;
    internal Brush Attention => PacerPalette.AttentionShade(Light);
    internal Brush Danger => PacerPalette.DangerShade(Light);
    internal Brush Paused => PacerPalette.PausedShade(Light);
    internal Brush Provider(string provider) => PacerPalette.ProviderShade(provider, Light, Accent);
    private static readonly Brush LightBackground = PacerPalette.Ink(243, 243, 243), DarkBackground = PacerPalette.Ink(32, 32, 32);
    private static readonly Brush LightNeutral = PacerPalette.Ink(27, 27, 27);
    private static readonly Brush LightTrack = PacerPalette.Ink(0, 0, 0, 46), DarkTrack = PacerPalette.Ink(255, 255, 255, 46);

    internal static bool IsLight(Color background) =>
        SettingsPalette.Contrast(background, Colors.Black) > SettingsPalette.Contrast(background, Colors.White);

    internal static bool SystemLight()
    {
        if (SystemParameters.HighContrast) return IsLight(SystemColors.WindowColor);
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
            return key?.GetValue("SystemUsesLightTheme") is not 0;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or System.Security.SecurityException) { return true; }
    }
}

/// The transparent face can be measured and rendered offscreen at 96 DPI using a device-pixel size.
internal sealed class TaskbarIconFace : Grid
{
    internal const int LogicalSize = 16;
    internal ActivityBadge? Badge { get; }
    internal Ellipse? WarningDot { get; }
    private static readonly Lazy<BitmapFrame> Logo = new(() =>
    {
        var bitmap = BitmapFrame.Create(new Uri(System.IO.Path.Combine(AppContext.BaseDirectory, "Assets/Pacer.ico")),
            BitmapCreateOptions.None, BitmapCacheOption.OnLoad);
        bitmap.Freeze(); return bitmap;
    });

    internal static TaskbarIconFace Create(TaskbarIcon icon, CompactProjection projection, EngineHeader? header, TaskbarInk ink, double size)
        => Drawing(icon, projection, header, ink, size).Create();

    internal sealed record FaceDrawing(TaskbarFaceKind Kind, EngineHeader? Header, BadgeOptions Options, CompactQuotaDrawing? Quota,
        bool WarningDot, TaskbarInk Ink, double Size, object? Content)
    {
        internal object Signature => (Kind, WarningDot, Ink, Size, Content);
        internal TaskbarIconFace Create() => new(Kind, Header, Options, Quota, WarningDot, Ink, Size);
    }

    internal static FaceDrawing Drawing(TaskbarIcon icon, CompactProjection projection, EngineHeader? header, TaskbarInk ink, double size)
    {
        var choices = projection.Choices;
        if (projection.SingleTaskCount && header is { ActiveCount: 1 }) header = header with { CoreSymbol = null };
        var options = new BadgeOptions(projection.SingleTaskPercent == true, choices.MultiRing, choices.MultiCore, choices.EndMark);
        var quota = QuotaDrawing(icon, projection);
        object? content = null;
        if (icon.Face == TaskbarFaceKind.Activity && header != null)
        {
            header = header with
            {
                ProgressFraction = Fraction(header.ProgressFraction), ProgressAverage = Fraction(header.ProgressAverage),
                ProgressTasks = header.ProgressTasks?.Select(task => task with { Fraction = Fraction(task.Fraction) }).ToArray()
            };
            content = ActivityBadge.StaticSignature(header, options, ink);
        }
        if (quota != null)
        {
            var rings = quota.Rings.Select(ring => ring with
            {
                Remaining = ring.Remaining is double value ? Math.Round(Math.Clamp(value, 0, 100), 1) : null,
                Time = Fraction(ring.Time)
            }).ToArray();
            quota = quota with { Rings = rings };
            content = (quota.RingStyle, string.Join("|", rings.Select(ring =>
            {
                bool faded = ring.Dimmed || ring.Remaining == null, exhausted = ring.Exhausted == true;
                var fill = exhausted || ring.Remaining is not > 0 ? null : ring.Low == true ? ink.Attention : ink.Provider(ring.Provider);
                return FormattableString.Invariant($"{faded}:{exhausted}:{(exhausted ? 0 : ring.Remaining ?? 0)}:{(faded ? null : ring.Time)}:{fill}");
            })));
        }
        var kind = icon.Face == TaskbarFaceKind.Activity && header == null ? TaskbarFaceKind.Logo : icon.Face;
        return new(kind, header, options, quota, icon.WarningDot, ink, size, content);
    }

    private static double? Fraction(double? value) => value is double fraction ? Math.Round(Math.Clamp(fraction, 0, 1), 3) : null;

    private static CompactQuotaDrawing? QuotaDrawing(TaskbarIcon icon, CompactProjection projection)
    {
        if (icon.Face != TaskbarFaceKind.Quota || icon.ComponentId is not { } id) return null;
        if (projection.Components.FirstOrDefault(item => item.Id == id) is { Visible: true } component)
        {
            var drawing = projection.TaskbarRingComponents?.FirstOrDefault(item => item.Id == id)?.Quota;
            if (drawing is { Rings.Length: > 0 }) return drawing;
            if (component.Quota is { Rings.Length: > 0 }) return component.Quota;
        }
        // A disabled provider or a balance without a budget has no Core ring reading.
        if (projection.Settings?.Quotas.GetValueOrDefault(id) is not { } quota) return null;
        var first = new CompactRing(quota.First.Provider, null, true);
        return quota.Second is { } second
            ? new([first, new(second.Provider, null, true)], "concentric", null) : new([first], "single", null);
    }

    internal TaskbarIconFace(TaskbarFaceKind kind, EngineHeader? activity, BadgeOptions options, CompactQuotaDrawing? quota,
        bool warningDot, TaskbarInk ink, double size)
    {
        Width = Height = size; ClipToBounds = true; IsHitTestVisible = false;
        FrameworkElement face;
        if (kind == TaskbarFaceKind.Activity && activity != null)
        {
            Badge = new ActivityBadge { Taskbar = ink };
            Badge.Update(activity, false, options); face = Badge;
        }
        else if (kind == TaskbarFaceKind.Quota && quota is { Rings.Length: > 0 })
        {
            var ring = new CompactQuotaGlyph { Taskbar = ink };
            ring.Update(quota, 20); face = ring;
        }
        else face = new Image { Source = Logo.Value, Width = 20, Height = 20 };
        Children.Add(new Viewbox { Child = face, Stretch = Stretch.Uniform });
        if (warningDot)
            Children.Add(WarningDot = new Ellipse { Width = size * .34, Height = size * .34, Fill = ink.Attention,
                Stroke = ink.Background, StrokeThickness = size / 16, HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Top });
    }
}
