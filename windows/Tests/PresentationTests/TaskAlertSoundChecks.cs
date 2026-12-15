using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using CodexPacer.Windows;

internal static class TaskAlertSoundChecks
{
    private static readonly TimeSpan Timeout = TimeSpan.FromSeconds(20);

    private sealed class Player : ITaskAlertSoundPlayer
    {
        internal UserNotificationState State = UserNotificationState.AcceptsNotifications;
        public UserNotificationState NotificationState => State;
        internal readonly List<string> Paths = [];
        public void Play(string path) => Paths.Add(path);
    }

    internal static async Task Run()
    {
        var media = Directory.CreateTempSubdirectory("pacer-sounds-");
        try
        {
            string wave = Path.Combine(media.FullName, "Bell.wav");
            var player = new Player();
            var sounds = new TaskAlertSounds(media.FullName, player);
            Check(sounds.Resolve(null) == "", "An empty media folder has no default");
            File.WriteAllText(wave, "");
            File.WriteAllText(Path.Combine(media.FullName, "Other.txt"), "");
            File.WriteAllText(Path.Combine(media.CreateSubdirectory("Theme").FullName, "Nested.wav"), "");
            Check(sounds.Names.SequenceEqual(["Bell"]) && sounds.Resolve("missing") == "Bell", "Only top-level WAV files can be the fallback");
            const string generic = "Windows Notify System Generic";
            File.WriteAllText(Path.Combine(media.FullName, generic + ".wav"), "");
            Check(sounds.Resolve(null) == generic && sounds.Resolve("bell") == "Bell", "The Windows default and saved names resolve to listed sounds");

            var prefs = new DesktopPreferences { TaskAlertSound = true, TaskAlertSoundName = "Bell", IslandAlertPopups = false,
                SystemNotifications = false, LastSettingsPane = "notifications" };
            await using var engine = new EngineClient();
            await CheckArrival(engine, prefs, sounds);
            Check(player.Paths.SequenceEqual([wave]), "A live batch plays once with pop-ups and system notifications off");

            player.State = UserNotificationState.Busy;
            await using var busyEngine = new EngineClient();
            await CheckArrival(busyEngine, prefs, sounds);
            Check(player.Paths.Count == 1, "Busy suppresses the live batch");
            foreach (var state in new[] { UserNotificationState.RunningD3DFullScreen, UserNotificationState.PresentationMode,
                         UserNotificationState.QuietTime, UserNotificationState.App })
            {
                player.State = state;
                sounds.PlayAlert("Bell");
            }
            Check(player.Paths.Count == 1, "Full-screen, presentation, quiet time and app states suppress playback");
            player.State = UserNotificationState.Busy;
            await CheckCard(engine, sounds, player, prefs with { TaskAlertSound = false }, generic);
            File.Delete(wave);
            int before = player.Paths.Count;
            sounds.Preview("Bell");
            Check(player.Paths.Count == before + 1 && player.Paths.Last() == Path.Combine(media.FullName, generic + ".wav"),
                "Removing the chosen file restores the Windows default");
            Console.WriteLine("PASS task alert sound: live batches, suppression states, the Notifications card and the Windows default");
        }
        finally { media.Delete(recursive: true); }
    }

    private static async Task CheckArrival(EngineClient engine, DesktopPreferences prefs, TaskAlertSounds sounds)
    {
        var island = new IslandWindow(engine, true, false, animationOverride: false, taskAlertSounds: sounds) { AllowClose = true, ShowActivated = false };
        try
        {
            island.ApplyPreferences(prefs);
            island.Show();
            var arrival = new TaskCompletionSource<EngineSnapshot>(TaskCreationOptions.RunContinuationsAsynchronously);
            engine.Snapshot += frame => { if (frame.Notices.Any(n => n.Alert?.InitialSummary != null)) arrival.TrySetResult(frame); };
            await engine.StartAsync(Path.Combine(AppContext.BaseDirectory, "Engine/PacerEngine.exe"), true, "en", prefs.EngineConfiguration(),
                referenceFixture: true, demoAlert: "many", demoAlertSound: true);
            var batch = await arrival.Task.WaitAsync(Timeout);
            island.ReceiveSnapshot(batch);
            island.ReceiveSnapshot(batch);
            Check(!island.ShowingAlert, "Pop-ups stay off when a sound arrives");
        }
        finally { island.StopPresentation(); island.Close(); }
    }

    private static async Task CheckCard(EngineClient engine, TaskAlertSounds sounds, Player player, DesktopPreferences prefs, string name)
    {
        DesktopPreferences saved = prefs;
        var session = new PreferencesSession(prefs, value => engine.SendAsync("configure", value), value => { saved = value; return true; });
        var window = new SettingsWindow(UiText.For(false), session, new DemoStartupRegistration(), true, false, engine,
            taskAlertSounds: sounds) { AllowClose = true, ShowActivated = false };
        try
        {
            window.Show();
            T Find<T>(string id) where T : FrameworkElement => Descendants(window).OfType<T>().Single(value => AutomationProperties.GetAutomationId(value) == id);
            CheckBox Toggle() => Find<CheckBox>("settings.reminders.alertSound");
            Button Picker() => Find<Button>("settings.reminders.sound");
            Check(!Picker().IsVisible && Find<Button>("settings.reminders.alertSound.info").IsVisible, "The sound switch shows its info button with the menu hidden");
            Toggle().IsChecked = true;
            await PresentationWait.UntilAsync(() => session.Current.TaskAlertSound && Picker().IsVisible && Picker().IsEnabled, "Turning on sound reveals the picker", Timeout);
            int before = player.Paths.Count;
            for (int selection = 1; selection <= 2; selection++)
            {
                var picker = Picker();
                picker.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                var item = picker.ContextMenu.Items.OfType<MenuItem>().Single(value => Equals(value.Header, name));
                await PresentationWait.UntilAsync(() => picker.ContextMenu.IsOpen && item.IsChecked == (selection == 2), "The menu marks the current sound", Timeout);
                picker.ContextMenu.IsOpen = false;
                item.RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
                await PresentationWait.UntilAsync(() => player.Paths.Count == before + selection, "Choosing the sound must play a preview while busy", Timeout);
                Check(saved.TaskAlertSoundName == name && Path.GetFileNameWithoutExtension(player.Paths.Last()) == name, "The preview uses the saved sound");
            }
            Toggle().IsChecked = false;
            await PresentationWait.UntilAsync(() => !session.Current.TaskAlertSound && !Picker().IsVisible, "Turning off sound hides the menu", Timeout);
        }
        finally { window.Close(); }
    }

    private static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
}
