using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace CodexPacer.Windows;

internal readonly record struct MotionBounds(double X, double Y, double Width, double Height);
internal enum MotionRest { Hidden, HiddenHover, Bar, Alert, Panel }
internal readonly record struct AlertParts(double First, double Second, double Third, double Fourth, double Fifth, double Sixth, double Seventh)
{
    internal double this[int index] => index switch
    {
        0 => First, 1 => Second, 2 => Third, 3 => Fourth, 4 => Fifth, 5 => Sixth, 6 => Seventh,
        _ => throw new ArgumentOutOfRangeException(nameof(index))
    };
}
internal readonly record struct AlertFace(bool HasAlert, double Shape, double SurfaceOpacity, double HeaderBlur, bool DidLand,
    bool Reduced, AlertParts Reveal, AlertParts Offset, AlertParts Blur, AlertParts Scale,
    double Badge, double Mark, double HaloScale, double HaloOpacity, double Wave, double Depth, double Glow);

// ABI 2, 50 doubles plus 12 optional fields for reveal indices 4..6. 0..3 bounds, 4..7 expansion/content/black opacity/finished, 8..12 velocities
// (width, height, anchor X/Y, expansion), 13..16 integral window, 17..20 hidden/feedback/header/handle opacity.
// 21..26 alert presence/shape/surface opacity/header blur/landing/reduced; 27..42 reveal/unit offset/blur/scale
// in icon/title/detail/trailing order; 43..49 badge/mark/halo scale/halo opacity/wave/depth/glow. No alert zeros 21..49.
internal readonly record struct MotionFrame(MotionBounds Bounds, MotionBounds Window, double Expansion,
    double Content, double BlackOpacity, bool Finished, double WidthVelocity, double HeightVelocity, double AnchorXVelocity,
    double AnchorYVelocity, double ExpansionVelocity, double Hidden, double Feedback, double Header, double HandleOpacity, AlertFace Alert)
{
    // A centered alert can start at a half point. Keep its exact width and height inside the integral HWND.
    internal MotionBounds Drawing => Hidden > 0 || Alert.HasAlert ? Bounds : Window;
}

/// <summary>Calls the original macOS Swift spring, without a second C# curve.</summary>
internal sealed class NativeMotion : IDisposable
{
    private static readonly object ModuleLock = new();
    private static Library? sharedLibrary;
    private static string? sharedPath;
    private readonly Library library;
    private readonly Motion handle;
    private readonly Retarget retarget;
    private readonly Sample sample;
    private readonly Canvas canvas;
    private readonly double[] buffer = new double[62];
    internal readonly double AlertWidth, AlertHeight, AlertSummaryHeight;
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate double Width();
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate double Height(int summary);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] internal delegate double Radius(double height);
    internal readonly Radius AlertRadius;

    internal NativeMotion(string directory, MotionBounds initial, MotionRest rest = MotionRest.Bar, bool blackHeader = false, int position = 0)
    {
        library = GetLibrary(directory);
        if (Export<Version>("pacer_motion_abi_version")() != 2) throw new InvalidDataException("Animation ABI mismatch.");
        AlertWidth = Export<Width>("pacer_alert_width")();
        var height = Export<Height>("pacer_alert_height");
        AlertHeight = height(0);
        AlertSummaryHeight = height(1);
        AlertRadius = Export<Radius>("pacer_alert_radius");
        var create = Export<Create>("pacer_motion_create");
        var destroy = Export<Destroy>("pacer_motion_destroy");
        retarget = Export<Retarget>("pacer_motion_retarget");
        sample = Export<Sample>("pacer_motion_sample");
        canvas = Export<Canvas>("pacer_motion_canvas");
        IntPtr motion = create(initial.X, initial.Y, initial.Width, initial.Height, (int)rest, blackHeader ? 1 : 0, position);
        if (motion == IntPtr.Zero) throw new ArgumentOutOfRangeException(nameof(initial));
        handle = new Motion(motion, destroy, library);
    }

    private static Library GetLibrary(string directory)
    {
        string path = Path.GetFullPath(Path.Combine(directory, "PacerWindowsBridge.dll"));
        // Swift metadata and its runtime stay loaded for this process. Calling
        // FreeLibrary while the CLR remains active blocks in runtime teardown.
        // Reuse one module; individual transitions still release their objects.
        lock (ModuleLock)
        {
            if (sharedLibrary == null)
            {
                var value = new Library(LoadLibraryExW(path, IntPtr.Zero, 0x100 | 0x1000));
                if (value.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error(), "The shared animation core could not load.");
                sharedLibrary = value; sharedPath = path;
            }
            else if (!string.Equals(sharedPath, path, StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("The animation module cannot change during a launch.");
            return sharedLibrary;
        }
    }

    internal void RetargetTo(MotionBounds target, MotionRest rest, double time, bool blackHeader = false, int position = 0, bool reduceMotion = false)
    {
        ObjectDisposedException.ThrowIf(handle.IsClosed, this);
        bool reference = false;
        try
        {
            handle.DangerousAddRef(ref reference);
            if (retarget(handle.DangerousGetHandle(), target.X, target.Y, target.Width, target.Height, (int)rest, blackHeader ? 1 : 0, position, reduceMotion ? 1 : 0, time) != 1)
                throw new ArgumentOutOfRangeException(nameof(target));
        }
        finally { if (reference) handle.DangerousRelease(); }
    }

    internal MotionFrame At(double time)
    {
        ObjectDisposedException.ThrowIf(handle.IsClosed, this);
        bool reference = false;
        try
        {
            handle.DangerousAddRef(ref reference);
            if (sample(handle.DangerousGetHandle(), time, buffer, buffer.Length) != 1) throw new ArgumentOutOfRangeException(nameof(time));
        }
        finally { if (reference) handle.DangerousRelease(); }
        AlertParts Parts(int i, int extra) => new(buffer[i], buffer[i + 1], buffer[i + 2], buffer[i + 3],
            buffer[extra], buffer[extra + 1], buffer[extra + 2]);
        return new(new(buffer[0], buffer[1], buffer[2], buffer[3]), new(buffer[13], buffer[14], buffer[15], buffer[16]),
            buffer[4], buffer[5], buffer[6], buffer[7] != 0, buffer[8], buffer[9], buffer[10], buffer[11], buffer[12],
            buffer[17], buffer[18], buffer[19], buffer[20], new(buffer[21] != 0, buffer[22], buffer[23], buffer[24],
                buffer[25] != 0, buffer[26] != 0, Parts(27, 50), Parts(31, 53), Parts(35, 56), Parts(39, 59),
                buffer[43], buffer[44], buffer[45], buffer[46], buffer[47], buffer[48], buffer[49]));
    }
    internal MotionFrame SettledAt(double time)
    {
        // Closing glass starts the backing fade only after the shell folds.
        // Reduced motion must finish that second phase without displaying it.
        _ = At(time + 2);
        return At(time + 3);
    }

    public void Dispose() => handle.Dispose();
    internal MotionBounds CanvasAt(double time)
    {
        ObjectDisposedException.ThrowIf(handle.IsClosed, this);
        bool reference = false; double[] bounds = new double[4];
        try
        {
            handle.DangerousAddRef(ref reference);
            if (canvas(handle.DangerousGetHandle(), time, bounds, bounds.Length) != 1) throw new ArgumentOutOfRangeException(nameof(time));
        }
        finally { if (reference) handle.DangerousRelease(); }
        return new(bounds[0], bounds[1], bounds[2], bounds[3]);
    }
    private T Export<T>(string name) where T : Delegate
    {
        IntPtr address = GetProcAddress(library, name);
        if (address == IntPtr.Zero) throw new InvalidDataException("The shared animation core has an incomplete ABI.");
        return Marshal.GetDelegateForFunctionPointer<T>(address);
    }
    internal static T SharedExport<T>(string directory, string name) where T : Delegate
    {
        IntPtr address = GetProcAddress(GetLibrary(directory), name);
        if (address == IntPtr.Zero) throw new InvalidDataException("The shared presentation core has an incomplete ABI.");
        return Marshal.GetDelegateForFunctionPointer<T>(address);
    }

    private sealed class Library : SafeHandleZeroOrMinusOneIsInvalid
    {
        internal Library(IntPtr value) : base(false) => SetHandle(value);
        protected override bool ReleaseHandle() => true;
    }
    private sealed class Motion : SafeHandleZeroOrMinusOneIsInvalid
    {
        private readonly Destroy destroy;
        private readonly Library library;
        internal Motion(IntPtr value, Destroy destroy, Library library) : base(true)
        {
            this.destroy = destroy; this.library = library;
            bool added = false;
            library.DangerousAddRef(ref added);
            SetHandle(value);
        }
        protected override bool ReleaseHandle() { destroy(handle); library.DangerousRelease(); return true; }
    }

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int Version();
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate IntPtr Create(double x, double y, double width, double height, int rest, int black, int position);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate void Destroy(IntPtr handle);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int Retarget(IntPtr handle, double x, double y, double width, double height, int rest, int black, int position, int reduceMotion, double time);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int Sample(IntPtr handle, double time, [Out] double[] buffer, int capacity);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int Canvas(IntPtr handle, double time, [Out] double[] buffer, int capacity);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern IntPtr LoadLibraryExW(string path, IntPtr file, uint flags);
    [DllImport("kernel32.dll", CharSet = CharSet.Ansi, ExactSpelling = true)] private static extern IntPtr GetProcAddress(Library library, string name);
}
