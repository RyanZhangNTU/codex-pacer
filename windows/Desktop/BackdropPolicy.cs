using System;

namespace CodexPacer.Windows;

internal enum BackdropReason { Classic, Available, OldSystem, TransparencyOff, HighContrast, SystemUnavailable, GraphicsUnavailable, DeviceLost }
internal readonly record struct BackdropSystemState(int Build, bool Transparency, bool HighContrast, bool Available = true);
internal readonly record struct BackdropDecision(string Preferred, bool Glass, BackdropReason Reason);
internal static class BackdropPolicy
{
    internal static BackdropDecision Resolve(string preferred, BackdropSystemState state, bool failed = false, bool lost = false)
    {
        // Black and graphite are opaque materials drawn by the island itself.
        if (preferred is "classic" or "graphite") return new(preferred, false, BackdropReason.Classic);
        // Light Liquid Glass is the same system material with a light wash.
        if (preferred is not ("liquidGlass" or "liquidGlassLight")) throw new ArgumentException("Unknown island appearance.");
        if (state.Build < 22621) return new(preferred, false, BackdropReason.OldSystem);
        if (!state.Available) return new(preferred, false, BackdropReason.SystemUnavailable);
        if (state.HighContrast) return new(preferred, false, BackdropReason.HighContrast);
        if (!state.Transparency) return new(preferred, false, BackdropReason.TransparencyOff);
        if (lost) return new(preferred, false, BackdropReason.DeviceLost);
        if (failed) return new(preferred, false, BackdropReason.GraphicsUnavailable);
        return new(preferred, true, BackdropReason.Available);
    }
}
internal sealed record BackdropFrame(int X, int Y, int Width, int Height, double Scale, double[] Polygon, bool Visible, double Opacity = 1, double? AlertShape = null, bool FixedWindow = false)
{
    internal bool SameGeometry(BackdropFrame other) => X == other.X && Y == other.Y && Width == other.Width && Height == other.Height
        && Scale == other.Scale && Visible == other.Visible && Opacity == other.Opacity && AlertShape == other.AlertShape
        && FixedWindow == other.FixedWindow && Polygon.AsSpan().SequenceEqual(other.Polygon);
}
internal interface IBackdropSystemSource : IDisposable
{
    BackdropSystemState Current { get; }
    event Action? Changed;
}
internal interface ICompositionBackdrop : IDisposable
{
    IntPtr WindowHandle { get; }
    event Action? DeviceRemoved;
    void Apply(BackdropFrame frame);
    void MakeBlack();
    void Hide();
}
