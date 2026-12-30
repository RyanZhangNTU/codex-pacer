using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;

namespace CodexPacer.Windows;

internal static class NativeWindowBounds
{
    internal static void MoveToDisplay(Window window, ScreenRectangle display)
    {
        var hwnd = new WindowInteropHelper(window).Handle;
        if (hwnd == IntPtr.Zero || !display.Valid || !GetWindowRect(hwnd, out var current)) return;
        int width = Math.Max(1, Math.Min(current.Right - current.Left, display.Right - display.Left));
        int height = Math.Max(1, Math.Min(current.Bottom - current.Top, display.Bottom - display.Top));
        if (!SetWindowPos(hwnd, IntPtr.Zero, display.Left + (display.Right - display.Left - width) / 2, display.Top, width, height, 0x0004 | 0x0010))
            throw new Win32Exception(Marshal.GetLastWin32Error());
    }
    internal static bool RaiseWithoutActivation(Window window)
        => RaiseWithoutActivation(new WindowInteropHelper(window).Handle, 0);
    private static bool RaiseWithoutActivation(IntPtr hwnd, uint flags)
        => SetWindowPos(hwnd, new IntPtr(-1), 0, 0, 0, 0, 0x0001 | 0x0002 | 0x0010 | flags);
    internal static bool DetachOwner(IntPtr hwnd)
    {
        SetWindowLongPtr(hwnd, -8 /* GWLP_HWNDPARENT */, IntPtr.Zero);
        return GetWindow(hwnd, 4 /* GW_OWNER */) == IntPtr.Zero;
    }
    // Verify that the island is back in the topmost band before raising its surfaces.
    internal static bool RestoreTopmost(IntPtr hwnd)
        => RaiseWithoutActivation(hwnd, 0x0200) && IsTopmost(hwnd) == true; // SWP_NOOWNERZORDER
    internal static void RaiseOwnedSurface(IntPtr owner, IntPtr surface)
    {
        if (surface != IntPtr.Zero && GetWindow(surface, 4) == owner) RaiseWithoutActivation(surface, 0x0200);
    }
    internal static bool? IsTopmost(IntPtr hwnd)
    {
        var style = GetWindowLongPtr(hwnd, -20); // GWL_EXSTYLE
        if (style == IntPtr.Zero && Marshal.GetLastPInvokeError() != 0) return null;
        return (style.ToInt64() & 0x8) != 0; // WS_EX_TOPMOST
    }
    internal static bool IsShown(IntPtr hwnd) => IsWindowVisible(hwnd) && !IsIconic(hwnd);
    internal static void Apply(Window window, MotionBounds bounds)
    {
        if (PresentationSource.FromVisual(window) is not HwndSource source || source.CompositionTarget == null)
        {
            window.Left = bounds.X; window.Top = bounds.Y; window.Width = bounds.Width; window.Height = bounds.Height;
            return;
        }
        // Move and resize the layered HWND together. Four WPF property
        // setters otherwise send separate native updates for the same frame.
        var transform = source.CompositionTarget.TransformToDevice;
        Point origin = transform.Transform(new Point(bounds.X, bounds.Y));
        Vector size = transform.Transform(new Vector(bounds.Width, bounds.Height));
        ApplyPixels(source.Handle, new(origin.X, origin.Y, size.X, size.Y));
    }
    internal static void MakeInputTransparent(Window window)
    {
        var handle = new WindowInteropHelper(window).Handle;
        const int exStyle = -20;
        SetWindowLongPtr(handle, exStyle, new IntPtr(GetWindowLongPtr(handle, exStyle).ToInt64() | 0x080000A0L));
    }
    /// A small window people can click without it taking focus from the app below.
    internal static void MakeNonActivating(Window window)
    {
        var handle = new WindowInteropHelper(window).Handle;
        const int exStyle = -20;
        SetWindowLongPtr(handle, exStyle, new IntPtr(GetWindowLongPtr(handle, exStyle).ToInt64() | 0x08000080L));
    }
    internal static void ApplyPixels(Window window, MotionBounds bounds)
        => ApplyPixels(new WindowInteropHelper(window).Handle, bounds);
    internal static void ClipToPolygon(IntPtr window, double[]? polygon)
    {
        IntPtr region = IntPtr.Zero;
        if (polygon is { Length: 0 })
        {
            region = CreateRectRgn(0, 0, 0, 0);
            if (region == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
        }
        else if (polygon != null)
        {
            var points = new RegionPoint[polygon.Length / 2];
            for (int i = 0; i < points.Length; i++)
                points[i] = new((int)Math.Round(polygon[2 * i], MidpointRounding.AwayFromZero), (int)Math.Round(polygon[2 * i + 1], MidpointRounding.AwayFromZero));
            region = CreatePolygonRgn(points, points.Length, 2); // WINDING
            if (region == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
        }
        ApplyRegion(window, region);
    }
    // The WPF clip can have several contours, including a hole for the alert.
    internal static void ClipDecoration(IntPtr window, Geometry clip, DpiScale dpi)
    {
        var path = clip.GetFlattenedPathGeometry(.25, ToleranceType.Absolute);
        var points = new List<RegionPoint>();
        var counts = new List<int>();
        void Add(Point point) => points.Add(new((int)Math.Round(point.X * dpi.DpiScaleX), (int)Math.Round(point.Y * dpi.DpiScaleY)));
        foreach (var figure in path.Figures)
        {
            int start = points.Count;
            Add(figure.StartPoint);
            foreach (var segment in figure.Segments)
            {
                if (segment is PolyLineSegment lines) foreach (Point point in lines.Points) Add(point);
                else if (segment is LineSegment line) Add(line.Point);
            }
            if (points.Count - start >= 3) counts.Add(points.Count - start);
            else points.RemoveRange(start, points.Count - start);
        }
        var region = counts.Count == 0 ? CreateRectRgn(0, 0, 0, 0)
            : CreatePolyPolygonRgn(points.ToArray(), counts.ToArray(), counts.Count, path.FillRule == FillRule.EvenOdd ? 1 : 2);
        if (region == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
        ApplyRegion(window, region);
    }
    private static void ApplyRegion(IntPtr window, IntPtr region)
    {
        if (SetWindowRgn(window, region, false) != 0) return;
        int error = Marshal.GetLastWin32Error();
        if (region != IntPtr.Zero) DeleteObject(region);
        throw new Win32Exception(error);
    }
    internal static void ClearLayeredPixels(IntPtr window)
    {
        if (!GetWindowRect(window, out var bounds)) throw new Win32Exception(Marshal.GetLastWin32Error());
        var size = new LayerSize(bounds.Right - bounds.Left, bounds.Bottom - bounds.Top);
        using var blank = new System.Drawing.Bitmap(size.Width, size.Height);
        IntPtr bitmap = blank.GetHbitmap(), memory = IntPtr.Zero;
        try
        {
            memory = CreateCompatibleDC(IntPtr.Zero);
            if (memory == IntPtr.Zero || SelectObject(memory, bitmap) == IntPtr.Zero)
                throw new Win32Exception(Marshal.GetLastWin32Error());
            var origin = default(RegionPoint);
            uint blend = 0; // AC_SRC_OVER with SourceConstantAlpha = 0 in the four-byte BLENDFUNCTION.
            if (!UpdateLayeredWindow(window, IntPtr.Zero, IntPtr.Zero, in size, memory, in origin, 0, in blend, 2 /* ULW_ALPHA */))
                throw new Win32Exception(Marshal.GetLastWin32Error());
        }
        finally
        {
            if (memory != IntPtr.Zero) DeleteDC(memory);
            DeleteObject(bitmap);
        }
    }
    private static void ApplyPixels(IntPtr handle, MotionBounds bounds)
    {
        static int Pixel(double value) => checked((int)Math.Round(value, MidpointRounding.AwayFromZero));
        int x = Pixel(bounds.X), y = Pixel(bounds.Y), width = Math.Max(1, Pixel(bounds.Width)), height = Math.Max(1, Pixel(bounds.Height));
        if (!GetWindowRect(handle, out var current)) throw new Win32Exception(Marshal.GetLastWin32Error());
        if (current.Left == x && current.Top == y && current.Right - current.Left == width && current.Bottom - current.Top == height) return;
        // WPF observes WM_MOVE/WM_SIZE and updates its DPs without issuing a
        // second resize. Do not activate the island or alter its Z order.
        if (!SetWindowPos(handle, IntPtr.Zero, x, y, width, height, 0x0004 | 0x0010))
            throw new Win32Exception(Marshal.GetLastWin32Error());
    }
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern bool IsIconic(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern IntPtr GetWindow(IntPtr hwnd, uint command);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW", SetLastError = true)] private static extern IntPtr GetWindowLongPtr(IntPtr hwnd, int index);
    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW")] private static extern IntPtr SetWindowLongPtr(IntPtr hwnd, int index, IntPtr value);
    [StructLayout(LayoutKind.Sequential)] private struct WindowRect { internal int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)] private readonly struct RegionPoint(int x, int y) { internal readonly int X = x, Y = y; }
    [StructLayout(LayoutKind.Sequential)] private readonly struct LayerSize(int width, int height) { internal readonly int Width = width, Height = height; }
    [DllImport("gdi32.dll", SetLastError = true)] private static extern IntPtr CreatePolygonRgn([In] RegionPoint[] points, int count, int fillMode);
    [DllImport("gdi32.dll", SetLastError = true)] private static extern IntPtr CreatePolyPolygonRgn([In] RegionPoint[] points, [In] int[] counts, int count, int fillMode);
    [DllImport("gdi32.dll", SetLastError = true)] private static extern IntPtr CreateRectRgn(int left, int top, int right, int bottom);
    [DllImport("gdi32.dll", SetLastError = true)] private static extern IntPtr CreateCompatibleDC(IntPtr dc);
    [DllImport("gdi32.dll", SetLastError = true)] private static extern IntPtr SelectObject(IntPtr dc, IntPtr value);
    [DllImport("gdi32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool DeleteDC(IntPtr dc);
    [DllImport("gdi32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool DeleteObject(IntPtr value);
    [DllImport("user32.dll", SetLastError = true)] private static extern int SetWindowRgn(IntPtr window, IntPtr region, [MarshalAs(UnmanagedType.Bool)] bool redraw);
    [DllImport("user32.dll", SetLastError = true)] [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetWindowRect(IntPtr window, out WindowRect rectangle);
    [DllImport("user32.dll", SetLastError = true)] [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool UpdateLayeredWindow(IntPtr window, IntPtr destination, IntPtr position, in LayerSize size,
        IntPtr source, in RegionPoint origin, uint colorKey, in uint blend, uint flags);
    [DllImport("user32.dll", SetLastError = true)] [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetWindowPos(IntPtr window, IntPtr after, int x, int y, int width, int height, uint flags);
}
