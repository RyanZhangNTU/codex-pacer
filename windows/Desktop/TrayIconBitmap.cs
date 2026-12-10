using System;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace CodexPacer.Windows;

internal static class TrayIconBitmap
{
    internal static IntPtr Create(TaskbarIconFace face)
    {
        int size = (int)face.Width, stride = size * 4;
        face.Measure(new Size(size, size)); face.Arrange(new Rect(0, 0, size, size));
        var target = new RenderTargetBitmap(size, size, 96, 96, PixelFormats.Pbgra32);
        target.Render(face);
        byte[] pixels = new byte[size * stride];
        target.CopyPixels(pixels, stride, 0);
        for (int index = 0; index < pixels.Length; index += 4)
        {
            int alpha = pixels[index + 3];
            if (alpha is 0 or 255) continue;
            for (int channel = index; channel < index + 3; channel++)
                pixels[channel] = (byte)Math.Min(255, (pixels[channel] * 255 + alpha / 2) / alpha);
        }

        var bitmap = new BitmapHeader { Size = (uint)Marshal.SizeOf<BitmapHeader>(), Width = size,
            Height = -size, Planes = 1, Bits = 32 };
        IntPtr color = CreateDIBSection(IntPtr.Zero, ref bitmap, 0, out var bits, IntPtr.Zero, 0);
        if (color == IntPtr.Zero) return IntPtr.Zero;
        IntPtr mask = IntPtr.Zero;
        try
        {
            Marshal.Copy(pixels, 0, bits, pixels.Length);
            // The color DIB supplies alpha. Use a zeroed 1-bpp mask with word-aligned rows.
            mask = CreateBitmap(size, size, 1, 1, new byte[((size + 15) / 16) * 2 * size]);
            if (mask == IntPtr.Zero) return IntPtr.Zero;
            var info = new IconInfo { Icon = 1, Mask = mask, Color = color };
            return CreateIconIndirect(ref info);
        }
        finally
        {
            if (mask != IntPtr.Zero) DeleteObject(mask);
            DeleteObject(color);
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct BitmapHeader
    {
        internal uint Size; internal int Width, Height; internal ushort Planes, Bits;
        internal uint Compression, ImageSize; internal int XPerMeter, YPerMeter; internal uint Colors, ImportantColors;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct IconInfo { internal int Icon; internal uint XHotspot, YHotspot; internal IntPtr Mask, Color; }
    [DllImport("gdi32.dll")] private static extern IntPtr CreateDIBSection(IntPtr dc, ref BitmapHeader header, uint usage, out IntPtr bits, IntPtr section, uint offset);
    [DllImport("gdi32.dll")] private static extern IntPtr CreateBitmap(int width, int height, uint planes, uint bits, byte[] pixels);
    [DllImport("gdi32.dll")] private static extern bool DeleteObject(IntPtr bitmap);
    [DllImport("user32.dll")] private static extern IntPtr CreateIconIndirect(ref IconInfo info);
}
