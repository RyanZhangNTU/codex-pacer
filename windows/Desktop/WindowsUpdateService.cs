using System;
using System.Globalization;
using System.IO;
using System.Threading;
using System.Threading.Tasks;

namespace CodexPacer.Windows;

internal sealed record WindowsUpdateStatus(bool Available, bool Busy, string MessageKey);

/// The update window, kept separate so the service has no WPF dependency.
internal interface IWindowsUpdatePresenter
{
    bool KeepsResultOpen => false;
    void Checking();
    void Offer(WindowsUpdatePackage package, bool manual);
    void UpToDate();
    // Only a manual check reports a failure; automatic checks fail quietly.
    void Failed();
}

internal sealed class WindowsUpdateService : IAsyncDisposable
{
    internal static readonly TimeSpan AutomaticInterval = TimeSpan.FromDays(1);
    /// An offer older than this is verified again before its download starts.
    internal static readonly TimeSpan OfferLifetime = TimeSpan.FromMinutes(30);
    internal const string SkipKey = "SkipThisVersion", AutomaticKey = "PacerAutomaticChecks", LastCheckKey = "PacerLastCheckUtc",
        PatchFailedKey = UpdateHandoff.PatchFailedKey,
        // When the last check failed, kept until one succeeds so a restart still shows it, as on the Mac.
        CheckFailedKey = "PacerCheckFailedUtc";
    private readonly UpdateFeedClient? client;
    private readonly PricingUpdates? pricing;
    private DateTimeOffset nextPricing;
    private CancellationTokenSource? pricingCheck;
    private readonly WindowsUpdateState? state;
    private readonly Func<DateTimeOffset> now;
    private readonly Action<Action> post;
    private readonly SemaphoreSlim operations = new(1, 1);
    private readonly CancellationTokenSource lifetime = new();
    private CancellationTokenSource? autoWake;
    private WindowsUpdateChannel? channel;
    private WindowsInstallationIdentity? identity;
    private string language = "en";
    private Action? installStarted;
    private volatile bool disposed, installing;
    private bool automatic;
    private DateTimeOffset lastCheck = DateTimeOffset.MinValue, lastSuccess = DateTimeOffset.MinValue, offeredAt;
    /// When a check last reached and verified the feed, if one ever has.
    internal DateTimeOffset? LastSuccess => lastSuccess == DateTimeOffset.MinValue ? null : lastSuccess;
    /// The last check, scheduled or manual, could not read the feed. A check
    /// that succeeds clears it; Settings and Overview then stop showing the ways
    /// to get the installer by hand.
    internal bool CheckFailed { get; private set; }
    private WindowsUpdatePackage? offer;
    private bool incremental;
    internal WindowsUpdateStatus Status { get; private set; } = new(false, false, "windows.updates.unconfigured");
    /// When Pacer last asked for an update, if it ever has.
    internal DateTimeOffset? LastCheck => lastCheck == DateTimeOffset.MinValue ? null : lastCheck;
    internal const string BannerDismissedKey = "PacerUpdateBannerDismissed";
    /// The version whose Overview banner was closed, kept across launches as the Mac's updateBannerDismissed.
    internal string? DismissedBanner
    {
        get { try { return state?.Read(BannerDismissedKey); } catch (Exception error) when (Recoverable(error)) { return null; } }
        set { try { state?.Write(BannerDismissedKey, value ?? ""); } catch (Exception error) when (Recoverable(error)) { } }
    }
    internal const string FailureDismissedKey = "PacerUpdateFailureDismissedUtc";
    /// The failed check whose Overview banner was closed, kept across launches as
    /// the Mac's updateFailureDismissed; the next failed check shows it again.
    internal DateTimeOffset? DismissedFailure
    {
        get
        {
            try { return state?.Read(FailureDismissedKey) is string saved && long.TryParse(saved, NumberStyles.Integer, CultureInfo.InvariantCulture, out long seconds) ? DateTimeOffset.FromUnixTimeSeconds(seconds) : null; }
            catch (Exception error) when (Recoverable(error)) { return null; }
        }
        set { try { state?.Write(FailureDismissedKey, value?.ToUnixTimeSeconds().ToString(CultureInfo.InvariantCulture) ?? ""); } catch (Exception error) when (Recoverable(error)) { } }
    }
    internal event Action<WindowsUpdateStatus>? Changed;
    internal IWindowsUpdatePresenter? Presenter { get; set; }
    /// What Install would download: the patch when it applies to this
    /// installation, otherwise the full installer.
    internal WindowsUpdatePackage? CurrentOffer => offer == null ? null : incremental ? offer.AsIncremental() : offer;
    internal WindowsUpdateService(Action<Action> post, UpdateFeedClient? client = null, WindowsUpdateState? state = null,
        Func<DateTimeOffset>? now = null, PricingUpdates? pricing = null)
    {
        this.post = post; this.client = client; this.state = state; this.now = now ?? (() => DateTimeOffset.UtcNow);
        this.pricing = pricing;
        if (pricing != null) nextPricing = this.now() + TimeSpan.FromMinutes(1);
    }
    internal Task LoadSavedPricingAsync() => pricing == null ? Task.CompletedTask : Task.Run(() => pricing.LoadSavedAsync(lifetime.Token));
    private void Publish(WindowsUpdateStatus value) { if (disposed) return; Status = value; Changed?.Invoke(value); }
    internal async Task InitializeAsync(WindowsUpdateChannel channel, WindowsInstallationIdentity identity, string language, bool automatic, Action installStarted)
    {
        if (client == null || disposed) return;
        this.channel = channel; this.identity = identity; this.language = language; this.installStarted = installStarted; this.automatic = automatic;
        try
        {
            await Task.Run(() =>
            {
                if (state?.Read(LastCheckKey) is string saved && long.TryParse(saved, NumberStyles.Integer, CultureInfo.InvariantCulture, out long seconds))
                    lastCheck = lastSuccess = DateTimeOffset.FromUnixTimeSeconds(seconds);
                if (state?.Read(CheckFailedKey) is string failed && long.TryParse(failed, NumberStyles.Integer, CultureInfo.InvariantCulture, out long failedAt)
                    && DateTimeOffset.FromUnixTimeSeconds(failedAt) is var at && at > lastSuccess)
                { lastCheck = at; CheckFailed = true; }
                state?.Write(AutomaticKey, automatic ? "1" : "0");
            }).WaitAsync(TimeSpan.FromSeconds(10));
            Publish(new(true, false, "updates.policy")); ArmAutomatic();
        }
        catch (Exception error) when (Recoverable(error)) { Publish(new(false, false, "windows.updates.failed")); }
    }
    internal async Task<string?> ReadReleaseNotesAsync()
    {
        if (disposed || installing || client == null || !Status.Available || Status.Busy) return null;
        string? notes = await client.ReadReleaseNotesAsync(lifetime.Token);
        return disposed ? null : notes;
    }
    internal Task<bool> CheckAsync() => CheckCore(manual: true);
    internal async Task<bool> CheckAutomaticIfDueAsync()
    {
        if (!automatic || disposed || installing || !Status.Available || Status.Busy) return false;
        var time = now();
        var app = time - lastCheck >= AutomaticInterval ? CheckCore(manual: false) : null;
        if (pricing != null && pricingCheck == null && time >= nextPricing)
        {
            using var check = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
            pricingCheck = check;
            try
            {
                bool success = await Task.Run(() => pricing.CheckAsync(check.Token));
                if (!check.IsCancellationRequested) nextPricing = now() + (success ? AutomaticInterval : TimeSpan.FromHours(1));
            }
            finally { pricingCheck = null; ArmAutomatic(); }
        }
        else if (app == null) ArmAutomatic();
        return app != null && await app;
    }
    private async Task<bool> CheckCore(bool manual)
    {
        if (client == null || disposed || installing || !Status.Available || Status.Busy || !await operations.WaitAsync(0)) return false;
        try
        {
            autoWake?.Cancel(); lastCheck = now();
            if (manual) { Publish(Status with { Busy = true, MessageKey = "updates.checking" }); Presenter?.Checking(); }
            WindowsUpdatePackage? found;
            try
            {
                found = await client.ReadOfferAsync(lifetime.Token);
                lastSuccess = lastCheck; CheckFailed = false;
                state?.Write(LastCheckKey, lastCheck.ToUnixTimeSeconds().ToString(CultureInfo.InvariantCulture));
                state?.Write(CheckFailedKey, "");
                // A manual check can still offer a skipped build.
                if (found != null && !manual && state?.Read(SkipKey) == found.Build.ToString()) found = null;
            }
            catch (Exception error) when (Recoverable(error))
            {
                if (disposed) return false;
                // Scheduled checks fail as visibly as manual ones: behind a network
                // that cannot reach GitHub, every check fails and nothing else says so.
                CheckFailed = true;
                try { state?.Write(CheckFailedKey, lastCheck.ToUnixTimeSeconds().ToString(CultureInfo.InvariantCulture)); }
                catch (Exception saving) when (Recoverable(saving)) { }
                Publish(Status with { MessageKey = "windows.updates.failed" });
                if (manual) Presenter?.Failed();
                return false;
            }
            bool usePatch = found != null && await Task.Run(() => PatchApplies(found));
            if (disposed) return false;
            offer = found;
            offeredAt = now();
            incremental = usePatch;
            if (found == null)
            {
                Publish(Status with { MessageKey = "updates.no_update" });
                if (manual) Presenter?.UpToDate();
                return true;
            }
            Publish(Status with { MessageKey = "windows.updates.available" });
            Presenter?.Offer(CurrentOffer!, manual);
            return true;
        }
        finally { FinishOperation(manual && Presenter?.KeepsResultOpen == true); }
    }
    /// Downloads and verifies the current offer into a new session directory.
    /// An offer older than OfferLifetime is verified again first; a different
    /// result replaces it and fails this download. A background check that is
    /// still running is waited for, and fails this download the same way if it
    /// changed the offer.
    internal async Task<VerifiedDownload> DownloadAsync(IProgress<UpdateProgress>? progress, CancellationToken cancellation)
    {
        if (client == null || identity == null || offer == null || disposed || installing) throw new InvalidOperationException("No update is offered.");
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(cancellation, lifetime.Token);
        var requested = offer;
        await operations.WaitAsync(linked.Token);
        try
        {
            if (disposed || installing) throw new InvalidOperationException("No update is offered.");
            if (offer != requested) throw new InvalidDataException("The offered update changed.");
            autoWake?.Cancel();
            Publish(Status with { Busy = true, MessageKey = "windows.updates.downloading" });
            if (now() - offeredAt > OfferLifetime)
            {
                var fresh = await client.ReadOfferAsync(linked.Token);
                if (fresh != offer)
                {
                    bool usePatch = fresh != null && await Task.Run(() => PatchApplies(fresh));
                    linked.Token.ThrowIfCancellationRequested();
                    offer = fresh;
                    incremental = usePatch;
                    offeredAt = now();
                    throw new InvalidDataException("The offered update changed.");
                }
                offeredAt = now();
            }
            linked.Token.ThrowIfCancellationRequested();
            var item = CurrentOffer ?? throw new InvalidOperationException("No update is offered.");
            string session = UpdateSessions.Create(identity);
            try { return await client.DownloadAsync(item, session, progress, linked.Token); }
            catch { UpdateSessions.Clean(identity.DataRoot); throw; }
        }
        finally { FinishOperation(Presenter?.KeepsResultOpen == true, offer == null ? "updates.no_update" : "windows.updates.available"); }
    }
    private void FinishOperation(bool keepBusy, string? messageKey = null)
    {
        try
        {
            if (disposed || installing) return;
            if (Status.Busy && !keepBusy) Publish(Status with { Busy = false, MessageKey = messageKey ?? Status.MessageKey });
            if (!Status.Busy) ArmAutomatic();
        }
        finally { operations.Release(); }
    }
    /// Hands a verified download to the helper; the app then quits.
    internal bool Install(VerifiedDownload download)
    {
        if (!operations.Wait(0)) return false;
        try
        {
            if (disposed || installing || channel == null || identity == null || offer == null || download.Package != CurrentOffer) return false;
            var prepared = UpdateHandoff.Prepare(download, channel, identity, Path.Combine(identity.Root, "Maintenance", "PacerMaintenance.exe"), language);
            UpdateHandoff.Start(prepared); installing = true;
            Publish(Status with { Busy = true, MessageKey = "windows.updates.installing" });
            post(() => installStarted?.Invoke()); return true;
        }
        finally { operations.Release(); }
    }
    // A patch is used only for the exact installation it was built from, and
    // not again for a build whose patch already failed to install here. The
    // installer checks every file again before it replaces anything.
    private bool PatchApplies(WindowsUpdatePackage package)
    {
        if (package.Patch is not { } patch || identity == null) return false;
        try
        {
            return state?.Read(PatchFailedKey) != package.Build.ToString() &&
                UpdateCatalog.InstalledManifest(identity.Root) == patch.BaseManifestSHA256;
        }
        catch (Exception error) when (Recoverable(error)) { return false; }
    }
    /// After a patch failed to install, offers the same update again, now as
    /// the full installer, without waiting for the next daily check.
    internal Task<bool> RetryAfterFailedPatchAsync() => CheckCore(manual: false);
    /// Remembers the offered build so automatic checks stay quiet about it.
    internal void Skip()
    {
        if (offer != null) try { state?.Write(SkipKey, offer.Build.ToString()); } catch (Exception error) when (Recoverable(error)) { }
        Dismiss();
    }
    /// Closes the update window: any unfinished download is discarded.
    internal void Dismiss()
    {
        if (disposed || installing) return;
        bool offered = offer != null;
        offer = null; incremental = false;
        if (identity != null) try { UpdateSessions.Clean(identity.DataRoot); } catch (Exception error) when (Recoverable(error)) { }
        Publish(Status with { Busy = false, MessageKey = offered || Status.MessageKey is "updates.checking" or "windows.updates.downloading" ? "updates.cancelled" : Status.MessageKey });
        ArmAutomatic();
    }
    private void ArmAutomatic()
    {
        autoWake?.Cancel(); autoWake?.Dispose(); autoWake = null;
        if (disposed || !automatic || state == null || !Status.Available || Status.Busy || installing) return;
        var wake = new CancellationTokenSource(); autoWake = wake;
        var time = now();
        TimeSpan delay = AutomaticInterval - (time - lastCheck);
        if (pricing != null && pricingCheck == null && nextPricing - time < delay) delay = nextPricing - time;
        if (delay < TimeSpan.FromSeconds(1)) delay = TimeSpan.FromSeconds(1);
        _ = WakeAutomatic(delay, wake.Token);
    }
    private async Task WakeAutomatic(TimeSpan delay, CancellationToken cancellation)
    {
        try { await Task.Delay(delay, cancellation); if (!cancellation.IsCancellationRequested) post(() => { if (!cancellation.IsCancellationRequested) _ = CheckAutomaticIfDueAsync(); }); }
        catch (OperationCanceledException) { }
    }
    internal async Task<bool> SetAutomaticAsync(bool value)
    {
        if (client == null || disposed || !Status.Available || !await operations.WaitAsync(0)) return false;
        try
        {
            await Task.Run(() => state?.Write(AutomaticKey, value ? "1" : "0")).WaitAsync(TimeSpan.FromSeconds(3));
            automatic = value;
            if (!automatic) pricingCheck?.Cancel();
            ArmAutomatic();
            return true;
        }
        catch (Exception error) when (Recoverable(error)) { Publish(Status with { MessageKey = "windows.updates.failed" }); return false; }
        finally { operations.Release(); }
    }
    internal async Task<bool> ApplyAutomaticAsync(bool value, PreferencesSession preferences)
    {
        bool previous = preferences.Current.AutomaticUpdates;
        if (!await SetAutomaticAsync(value)) { _ = await SetAutomaticAsync(previous); return false; }
        if (await preferences.ChangeAsync(current => current with { AutomaticUpdates = value }) == PreferencesApplyResult.Applied) return true;
        _ = await SetAutomaticAsync(previous); return false;
    }
    internal static bool Recoverable(Exception error) => error is IOException or InvalidDataException or UnauthorizedAccessException or InvalidOperationException
        or ArgumentException or System.ComponentModel.Win32Exception or TimeoutException or OperationCanceledException or System.Text.Json.JsonException
        or System.Security.Cryptography.CryptographicException or System.Net.Http.HttpRequestException;
    public ValueTask DisposeAsync()
    {
        if (disposed) return ValueTask.CompletedTask;
        disposed = true; autoWake?.Cancel(); autoWake?.Dispose(); lifetime.Cancel();
        client?.Dispose(); pricing?.Dispose();
        return ValueTask.CompletedTask;
    }
}
