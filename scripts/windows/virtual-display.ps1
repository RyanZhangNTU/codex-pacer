param(
    [ValidateSet('Status', 'Attach', 'Detach')][string]$Action = 'Status',
    # The adapter name the display driver reports, as Device Manager shows it.
    [ValidateNotNullOrEmpty()][string]$Adapter = 'Virtual Display Driver')

# Attaches or detaches an IddCx virtual display, the same switch as Settings > Display >
# "Disconnect this display". It needs no administrator rights and leaves the driver installed.
# A detached display shows no windows, so nothing can be lost on a screen no one looks at.
# Attach prints the device name; it places the display to the right of the others, top-aligned.
$ErrorActionPreference = 'Stop'

if (-not ('PacerVirtualDisplay' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class PacerVirtualDisplay
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct DisplayDevice
    {
        public int cb;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string DeviceName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceString;
        public int StateFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceID;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceKey;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct DevMode
    {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
        public short dmSpecVersion, dmDriverVersion, dmSize, dmDriverExtra;
        public int dmFields;
        public int dmPositionX, dmPositionY, dmDisplayOrientation, dmDisplayFixedOutput;
        public short dmColor, dmDuplex, dmYResolution, dmTTOption, dmCollate;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
        public short dmLogPixels;
        public int dmBitsPerPel, dmPelsWidth, dmPelsHeight, dmDisplayFlags, dmDisplayFrequency;
        public int dmICMMethod, dmICMIntent, dmMediaType, dmDitherType, dmReserved1, dmReserved2, dmPanningWidth, dmPanningHeight;
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumDisplayDevices(string device, int index, ref DisplayDevice info, int flags);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumDisplaySettings(string device, int mode, ref DevMode info);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int ChangeDisplaySettingsEx(string device, ref DevMode mode, IntPtr window, int flags, IntPtr param);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int ChangeDisplaySettingsEx(string device, IntPtr mode, IntPtr window, int flags, IntPtr param);

    const int AttachedToDesktop = 0x1, PrimaryDevice = 0x4, MirroringDriver = 0x8;
    const int CurrentSettings = -1;
    const int Position = 0x20, Width = 0x80000, Height = 0x100000;
    const int UpdateRegistry = 0x1, NoReset = 0x10000000;

    static DevMode NewMode()
    {
        var mode = new DevMode { dmDeviceName = "", dmFormName = "" };
        mode.dmSize = (short)Marshal.SizeOf(typeof(DevMode));
        return mode;
    }

    static IEnumerable<DisplayDevice> Devices()
    {
        for (int index = 0; ; index++)
        {
            var device = new DisplayDevice { cb = Marshal.SizeOf(typeof(DisplayDevice)) };
            if (!EnumDisplayDevices(null, index, ref device, 0)) yield break;
            if ((device.StateFlags & MirroringDriver) == 0) yield return device;
        }
    }

    static DisplayDevice Find(string adapter)
    {
        var found = new List<DisplayDevice>();
        foreach (var device in Devices())
            if (string.Equals(device.DeviceString, adapter, StringComparison.OrdinalIgnoreCase)) found.Add(device);
        if (found.Count != 1)
            throw new InvalidOperationException(string.Format("Expected one display output named '{0}', found {1}.", adapter, found.Count));
        return found[0];
    }

    // "<device> attached|detached [<left>,<top> <width>x<height>]"
    public static string Status(string adapter)
    {
        var device = Find(adapter);
        if ((device.StateFlags & AttachedToDesktop) == 0) return device.DeviceName + " detached";
        var mode = NewMode();
        if (!EnumDisplaySettings(device.DeviceName, CurrentSettings, ref mode)) return device.DeviceName + " attached";
        return string.Format("{0} attached {1},{2} {3}x{4}", device.DeviceName, mode.dmPositionX, mode.dmPositionY, mode.dmPelsWidth, mode.dmPelsHeight);
    }

    static void Apply(string name, DevMode mode)
    {
        int result = ChangeDisplaySettingsEx(name, ref mode, IntPtr.Zero, UpdateRegistry | NoReset, IntPtr.Zero);
        if (result != 0) throw new InvalidOperationException(string.Format("Windows refused the display change for {0} ({1}).", name, result));
        result = ChangeDisplaySettingsEx(null, IntPtr.Zero, IntPtr.Zero, 0, IntPtr.Zero);
        if (result != 0) throw new InvalidOperationException(string.Format("Windows could not apply the display change ({0}).", result));
    }

    // Returns true when this call changed the display, false when it was already attached.
    public static bool Attach(string adapter)
    {
        var device = Find(adapter);
        if ((device.StateFlags & AttachedToDesktop) != 0) return false;
        // Prefer 1920x1080; otherwise use the largest mode the driver offers.
        DevMode best = NewMode(); bool any = false;
        for (int index = 0; ; index++)
        {
            var mode = NewMode();
            if (!EnumDisplaySettings(device.DeviceName, index, ref mode)) break;
            bool preferred = mode.dmPelsWidth == 1920 && mode.dmPelsHeight == 1080;
            bool bestPreferred = any && best.dmPelsWidth == 1920 && best.dmPelsHeight == 1080;
            if (!any || (preferred && !bestPreferred) || (!bestPreferred && (long)mode.dmPelsWidth * mode.dmPelsHeight > (long)best.dmPelsWidth * best.dmPelsHeight))
            { best = mode; any = true; }
        }
        if (!any) throw new InvalidOperationException("The virtual display offers no modes.");
        int right = 0, top = 0;
        foreach (var other in Devices())
        {
            if ((other.StateFlags & AttachedToDesktop) == 0) continue;
            var mode = NewMode();
            if (!EnumDisplaySettings(other.DeviceName, CurrentSettings, ref mode)) continue;
            right = Math.Max(right, mode.dmPositionX + mode.dmPelsWidth);
            if ((other.StateFlags & PrimaryDevice) != 0) top = mode.dmPositionY;
        }
        var wanted = NewMode();
        wanted.dmFields = Position | Width | Height;
        wanted.dmPositionX = right; wanted.dmPositionY = top;
        wanted.dmPelsWidth = best.dmPelsWidth; wanted.dmPelsHeight = best.dmPelsHeight;
        Apply(device.DeviceName, wanted);
        return true;
    }

    // Returns true when this call changed the display, false when it was already detached.
    public static bool Detach(string adapter)
    {
        var device = Find(adapter);
        if ((device.StateFlags & AttachedToDesktop) == 0) return false;
        if ((device.StateFlags & PrimaryDevice) != 0) throw new InvalidOperationException("The virtual display is the primary display; it stays attached.");
        var none = NewMode();
        none.dmFields = Position | Width | Height;
        Apply(device.DeviceName, none);
        return true;
    }
}
'@
}

switch ($Action) {
    'Status' { [PacerVirtualDisplay]::Status($Adapter) }
    'Attach' { $changed = [PacerVirtualDisplay]::Attach($Adapter); [pscustomobject]@{ Changed = $changed; Status = [PacerVirtualDisplay]::Status($Adapter) } }
    'Detach' { $changed = [PacerVirtualDisplay]::Detach($Adapter); [pscustomobject]@{ Changed = $changed; Status = [PacerVirtualDisplay]::Status($Adapter) } }
}
