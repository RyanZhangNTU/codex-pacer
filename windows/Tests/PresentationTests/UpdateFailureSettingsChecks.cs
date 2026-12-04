using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using CodexPacer.Windows;
using Org.BouncyCastle.Crypto.Parameters;
using Org.BouncyCastle.Crypto.Signers;
using Org.BouncyCastle.Security;

// Settings after an update check that could not reach GitHub, as behind a
// network without it: Overview's banner, the sidebar's Help & Updates line
// and the recovery panel in Help & Updates' card.
internal static class UpdateFailureSettingsChecks
{
    internal static async Task Run(string language, bool dark, string output)
    {
        var ui = UiText.For(language == "zh-Hans");
        string root = Path.Combine(Path.GetTempPath(), "pacer-update-failure-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        var feed = new TestFeed();
        var channel = new WindowsUpdateChannel(new Uri(WindowsUpdateChannel.ReleaseFeed), feed.PublicKey, null);
        await using var updates = new WindowsUpdateService(action => action(),
            new UpdateFeedClient(channel, "x64", new Version(4, 5, 0, 87), new Version(10, 0, 26100), language, feed),
            new WindowsUpdateState(Path.Combine(root, "state.json")));
        await updates.InitializeAsync(channel, new WindowsInstallationIdentity(Path.Combine(root, "app"), null), language, false, () => { });
        Check(!await updates.CheckAsync() && updates.CheckFailed && updates.LastSuccess == null, "A check that cannot reach GitHub fails and is kept for Settings");
        await using var engine = new EngineClient();
        var preferences = new DesktopPreferences { IslandAppearance = "classic", LastSettingsPane = "overview", ProviderModes = new()
            { ["codex"] = "enabled", ["claude"] = "enabled", ["deepseek"] = "enabled" } };
        var session = new PreferencesSession(preferences, async value => await engine.SendAsync("configure", value), _ => true);
        await engine.StartAsync(Path.Combine(AppContext.BaseDirectory, "Engine/PacerEngine.exe"), true, language, preferences.EngineConfiguration(), referenceFixture: true);
        var window = new SettingsWindow(ui, session, new Startup(), true, dark, engine, Task.CompletedTask, updater: updates)
            { ShowActivated = false, IsHitTestVisible = false, Width = 1000, Height = 780 };
        string name = language + (dark ? "-dark" : "-light");
        try
        {
            window.Show(); await Pump();
            await Until(() => Has(window, "settings.overview.update_failure"), "Overview shows the failed check");
            Capture(window, Path.Combine(output, "update-failure-overview-" + name + ".png"));
            var close = Find<Button>(window, "settings.overview.update_failure_close");
            ((System.Windows.Automation.Provider.IInvokeProvider)new System.Windows.Automation.Peers.ButtonAutomationPeer(close)
                .GetPattern(System.Windows.Automation.Peers.PatternInterface.Invoke)).Invoke();
            await Until(() => !Has(window, "settings.overview.update_failure")
                && updates.DismissedFailure?.ToUnixTimeSeconds() == updates.LastCheck?.ToUnixTimeSeconds(),
                "Closing the banner hides this failure, and keeps that across launches as on the Mac");
            await RememberHelp();
            await window.NavigateAsync("about"); await Pump();
            Check(Find<RadioButton>(window, "settings.about.whatsNew").IsChecked == true, "A failed check opens What's New over remembered Help");
            await Until(() => Find<FrameworkElement>(window, "settings.update.recovery") is { IsVisible: true } && Has(window, "update.recovery.retry"),
                "Help & Updates shows what to try and where else to get Pacer");
            Capture(window, Path.Combine(output, "update-failure-about-" + name + ".png"));
            await RememberHelp();
            feed.Online = true;
            Check(await updates.CheckAsync() && !updates.CheckFailed && updates.CurrentOffer != null, "The next check finds an installable update");
            await window.NavigateAsync("about"); await Pump();
            Check(Find<RadioButton>(window, "settings.about.whatsNew").IsChecked == true && Find<Button>(window, "settings.update.install").IsVisible,
                "An installable update opens What's New over remembered Help");

            async Task RememberHelp()
            {
                await window.NavigateAsync("about");
                Find<RadioButton>(window, "settings.about.help").IsChecked = true;
                await Until(() => Has(window, "help.bar.picture"), "Help remains available after a check");
                await window.NavigateAsync("general");
            }
        }
        finally
        {
            window.AllowClose = true; window.Close();
            try { Directory.Delete(root, true); } catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        }
        Console.WriteLine("PASS update failure in Settings " + name + ": Overview banner, sidebar line and Help & Updates' recovery panel after an offline check");
    }
    private sealed class TestFeed : HttpMessageHandler
    {
        private readonly Ed25519PrivateKeyParameters key = new(new SecureRandom());
        internal string PublicKey => Convert.ToBase64String(key.GeneratePublicKey().GetEncoded());
        internal bool Online;

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellation)
        {
            if (!Online) throw new HttpRequestException("Synthetic network without GitHub");
            byte[] xml = Encoding.UTF8.GetBytes($"""
                <rss xmlns:s="{UpdateCatalog.Sparkle}"><channel><item>
                <s:version>4.5.1.88</s:version><s:shortVersionString>4.5.1</s:shortVersionString>
                <s:minimumSystemVersion>10.0.19041</s:minimumSystemVersion>
                <enclosure url="https://example.test/setup.exe" length="1" s:os="windows-x64" s:edSignature="{Sign([0])}"/>
                </item></channel></rss>
                """);
            byte[] header = Encoding.ASCII.GetBytes(UpdateCatalog.SignaturePrefix + Sign(xml) + " -->\n");
            return Task.FromResult(new HttpResponseMessage(System.Net.HttpStatusCode.OK)
                { RequestMessage = request, Content = new ByteArrayContent([.. header, .. xml]) });
        }

        private string Sign(byte[] data)
        {
            var signer = new Ed25519Signer(); signer.Init(true, key); signer.BlockUpdate(data, 0, data.Length);
            return Convert.ToBase64String(signer.GenerateSignature());
        }
    }
    private sealed class Startup : IStartupRegistration { public StartupRegistrationState Read() => new(false, true); public bool Set(bool enabled) => true; }
    private static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
    private static async Task Pump() => await Dispatcher.Yield(DispatcherPriority.ContextIdle);
    private static async Task Until(Func<bool> condition, string message)
    {
        var clock = Stopwatch.StartNew();
        while (!condition() && clock.Elapsed < PresentationWait.Limit) { await Task.Delay(50); await Pump(); }
        Check(condition(), message); await Pump();
    }
    private static void Capture(Window window, string file)
    {
        var value = (FrameworkElement)window.Content; value.UpdateLayout();
        var bitmap = new RenderTargetBitmap((int)Math.Ceiling(value.ActualWidth), (int)Math.Ceiling(value.ActualHeight), 96, 96, PixelFormats.Pbgra32); bitmap.Render(value);
        var encoder = new PngBitmapEncoder(); encoder.Frames.Add(BitmapFrame.Create(bitmap)); using var stream = File.Create(file); encoder.Save(stream);
    }
    private static IEnumerable<DependencyObject> Descendants(DependencyObject root)
    {
        yield return root;
        foreach (object child in LogicalTreeHelper.GetChildren(root)) if (child is DependencyObject node) foreach (var value in Descendants(node)) yield return value;
        if (root is Visual or System.Windows.Media.Media3D.Visual3D)
            for (int i = 0; i < VisualTreeHelper.GetChildrenCount(root); i++) foreach (var value in Descendants(VisualTreeHelper.GetChild(root, i))) yield return value;
    }
    private static bool Has(DependencyObject root, string id) => Descendants(root).OfType<FrameworkElement>().Any(value => AutomationProperties.GetAutomationId(value) == id);
    private static T Find<T>(DependencyObject root, string id) where T : FrameworkElement =>
        Descendants(root).OfType<T>().First(value => AutomationProperties.GetAutomationId(value) == id);
}
