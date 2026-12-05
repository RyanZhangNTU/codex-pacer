using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;

namespace CodexPacer.Windows;

internal enum UserNotificationState
{
    Unknown = 0, NotPresent = 1, Busy = 2, RunningD3DFullScreen = 3, PresentationMode = 4,
    AcceptsNotifications = 5, QuietTime = 6, App = 7
}

internal interface ITaskAlertSoundPlayer
{
    UserNotificationState NotificationState { get; }
    void Play(string path);
}

internal sealed class TaskAlertSounds
{
    internal static readonly TaskAlertSounds SystemSounds = new(
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "Media"), new WindowsPlayer());
    private readonly string directory;
    private readonly ITaskAlertSoundPlayer player;
    internal TaskAlertSounds(string directory, ITaskAlertSoundPlayer player)
    {
        this.directory = directory;
        this.player = player;
    }

    internal IReadOnlyList<string> Names
    {
        get
        {
            try
            {
                return Directory.EnumerateFiles(directory, "*.wav", SearchOption.TopDirectoryOnly)
                    .Select(path => Path.GetFileNameWithoutExtension(path)).Where(name => name.Length > 0)
                    .Order(StringComparer.OrdinalIgnoreCase).ToArray();
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return []; }
        }
    }

    internal string Resolve(string? saved) => Resolve(saved, Names);
    internal static string Resolve(string? saved, IReadOnlyList<string> names)
    {
        string? Find(string? name) => names.FirstOrDefault(item => string.Equals(item, name, StringComparison.OrdinalIgnoreCase));
        return Find(saved) ?? Find("Windows Notify System Generic") ?? names.FirstOrDefault() ?? "";
    }

    internal void PlayAlert(string name)
    {
        if (player.NotificationState is UserNotificationState.Busy or UserNotificationState.RunningD3DFullScreen
            or UserNotificationState.PresentationMode or UserNotificationState.App or UserNotificationState.QuietTime) return;
        Preview(name);
    }

    internal void Preview(string name)
    {
        string resolved = Resolve(name);
        if (resolved.Length > 0) player.Play(Path.Combine(directory, resolved + ".wav"));
    }

    private sealed class WindowsPlayer : ITaskAlertSoundPlayer
    {
        private const uint SndAsync = 0x1, SndNoDefault = 0x2, SndFilename = 0x20000, SndSystem = 0x200000;
        public UserNotificationState NotificationState => SHQueryUserNotificationState(out var state) >= 0 ? state : UserNotificationState.Unknown;
        public void Play(string path) => PlaySound(path, IntPtr.Zero, SndFilename | SndAsync | SndNoDefault | SndSystem);

        [DllImport("shell32.dll", ExactSpelling = true)]
        private static extern int SHQueryUserNotificationState(out UserNotificationState state);
        [DllImport("winmm.dll", EntryPoint = "PlaySoundW", ExactSpelling = true, CharSet = CharSet.Unicode)]
        private static extern bool PlaySound(string sound, IntPtr module, uint flags);
    }
}
