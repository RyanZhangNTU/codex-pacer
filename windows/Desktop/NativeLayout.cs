using System;
using System.Runtime.InteropServices;

namespace CodexPacer.Windows;

[Flags]
internal enum FlatSides { None = 0, Top = 1, Bottom = 2, Left = 4, Right = 8 }
internal readonly record struct AlertPlacement(MotionBounds Frame, int Anchor, FlatSides Flat, bool AtNotch);

internal readonly record struct IslandLayout(MotionBounds Target, double CanvasWidth, double CanvasHeight,
    double HeaderHeight, bool Attached, int Position, double NotchWidth)
{
    internal IslandEdge Dock { get; init; } = LegacyDock(Position);
    internal bool OpensUp { get; init; }
    internal int? Anchor { get; init; }
    internal int MotionAnchor => Anchor ?? Position;
    internal IslandEdge? HiddenEdge => Attached ? null : Dock;
    // The old center position floats below the top. Its alert still opens at the top.
    internal IslandEdge AlertEdge => !Anchor.HasValue && Position == 0 ? IslandEdge.Top : Dock;
    internal static IslandEdge LegacyDock(int position) => position switch
    {
        1 or 2 => IslandEdge.Left, 3 or 4 => IslandEdge.Right, _ => IslandEdge.Free
    };
    private readonly double stripWidth;
    /// Width of the docked strip for the measured bar size.
    internal double StripWidth { get => stripWidth > 0 ? stripWidth : 32; init => stripWidth = value; }
}

internal sealed class NativeLayout
{
    private readonly Layout layout;
    private readonly Layout placeAlert;
    private readonly Layout hiddenFrame;
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate int CheckHide(int place);
    private readonly CheckHide checkHide;
    private readonly double[] output = new double[11];
    internal NativeLayout(string directory)
    {
        layout = NativeMotion.SharedExport<Layout>(directory, "pacer_layout_frame");
        placeAlert = NativeMotion.SharedExport<Layout>(directory, "pacer_alert_place");
        hiddenFrame = NativeMotion.SharedExport<Layout>(directory, "pacer_hidden_frame");
        checkHide = NativeMotion.SharedExport<CheckHide>(directory, "pacer_hidden_can_hide");
    }
    private static int Place(IslandEdge? edge) => edge.HasValue ? (int)edge.Value : -1;
    internal bool CanHide(IslandEdge? edge) => checkHide(Place(edge)) != 0;
    internal MotionBounds? HiddenFrame(MotionBounds bar, IslandEdge? edge, bool feedback)
    {
        double[] input = [bar.X, bar.Y, bar.Width, bar.Height, Place(edge), feedback ? 1 : 0];
        return hiddenFrame(input, input.Length, output, output.Length) switch
        {
            1 => new MotionBounds(output[0], output[1], output[2], output[3]),
            0 => null,
            _ => throw new ArgumentOutOfRangeException(nameof(bar))
        };
    }
    internal AlertPlacement PlaceAlert(MotionBounds screen, MotionBounds work, bool attached, MotionBounds bar,
        IslandEdge edge, int anchor, double width, double height)
    {
        double[] input = [screen.X, screen.Y, screen.Width, screen.Height, work.X, work.Y, work.Width, work.Height,
            bar.X, bar.Y, bar.Width, bar.Height, attached ? 0 : 1, (int)edge, anchor, width, height];
        double[] placed = new double[7];
        if (placeAlert(input, input.Length, placed, placed.Length) != 1) throw new ArgumentOutOfRangeException(nameof(bar));
        return new(new(placed[0], placed[1], placed[2], placed[3]), (int)placed[4], (FlatSides)(int)placed[5], placed[6] != 0);
    }
    /// `size` indexes Core's CompactBarSize cases: small, standard, large, extra large.
    internal IslandLayout Measure(MotionBounds screen, MotionBounds workArea, int displayMode, double safeTop,
        double notchWidth, int position, bool expanded, double contentWidth, double contentHeight, double headerWidth, double stripHeight, int size = 1)
    {
        double[] input = [screen.X, screen.Y, screen.Width, screen.Height, workArea.X, workArea.Y, workArea.Width, workArea.Height,
            displayMode, safeTop, notchWidth, position, expanded ? 1 : 0, contentWidth, contentHeight, headerWidth, stripHeight, Math.Clamp(size, 0, 3)];
        if (layout(input, input.Length, output, output.Length) != 1) throw new ArgumentOutOfRangeException(nameof(contentWidth));
        return new(new(output[0], output[1], output[2], output[3]), output[4], output[5], output[6], output[7] != 0, (int)output[8], output[9])
            { StripWidth = output[10] };
    }
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate int Layout([In] double[] input, int count, [Out] double[] output, int capacity);
}
