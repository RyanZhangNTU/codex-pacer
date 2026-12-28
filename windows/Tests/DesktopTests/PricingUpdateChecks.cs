using System.Net;
using System.Security.Cryptography;
using System.Text;
using CodexPacer.Windows;

internal static partial class WindowsUpdateChecks
{
    private const string Primary = "https://raw.githubusercontent.com/RyanZhangNTU/codex-pacer/pricing/history-pricing-v1.signed";
    private const string Mirror = "https://cdn.jsdelivr.net/gh/RyanZhangNTU/codex-pacer@pricing/history-pricing-v1.signed";

    private static byte[] SignedPrices(SigningFixture key, byte[] body) =>
        [.. Encoding.ASCII.GetBytes("pacer-pricing-ed25519:" + key.Sign(body) + "\n"), .. body];

    private static async Task PricingChecks(SigningFixture key, string root)
    {
        string saved = Path.Combine(root, "Pricing", "history-pricing-v1.signed");
        byte[] good = SignedPrices(key, "first\n"u8.ToArray()), other = SignedPrices(key, "second"u8.ToArray());
        byte[] forged = good.ToArray();
        forged[^1] ^= 1;
        var routes = new Routes();
        var sent = new List<(string Path, string Digest, byte[] File)>();
        PricingUpdates.Reply? answer = new("2099-01-01", "installed");
        bool reject = false;
        Task<PricingUpdates.Reply?> Install(string path, string digest, CancellationToken cancellation)
        {
            sent.Add((path, digest, File.ReadAllBytes(path)));
            if (reject) throw new EngineCommandException("pricingInvalid");
            return Task.FromResult<PricingUpdates.Reply?>(answer);
        }
        using var pricing = new PricingUpdates(root, Install, routes, key.Public);
        pricing.Verify(good);
        Reject(() => pricing.Verify(forged), "Changing one signed byte must fail");
        Reject(() => pricing.Verify(SignedPrices(new SigningFixture(), Payload)), "Another signing key cannot supply prices");
        Reject(() => pricing.Verify(good[1..]), "A pricing signature needs its marker");
        int newline = Array.IndexOf(good, (byte)'\n');
        Reject(() => pricing.Verify([.. good[..newline], (byte)'\r', .. good[newline..]]), "Base64 whitespace is refused as in Core");
        int header = newline + 1;
        pricing.Verify(SignedPrices(key, new byte[PricingUpdates.MaximumBytes - header]));
        byte[] oversized = SignedPrices(key, new byte[PricingUpdates.MaximumBytes - header + 1]);
        Reject(() => pricing.Verify(oversized), "A signed pricing file cannot exceed the byte limit");

        routes.Serve(Primary, forged);
        routes.Serve(Mirror, good);
        Check(await pricing.CheckAsync() && routes.Calls.Select(uri => uri.AbsoluteUri).SequenceEqual([Primary, Mirror]) &&
            sent.Count == 1 && sent[0].Path == saved && sent[0].File.SequenceEqual(good) &&
            sent[0].Digest == Convert.ToHexStringLower(SHA256.HashData(good)), "Only the verified mirror copy reaches the engine, already saved and hashed whole");
        routes.Calls.Clear();
        answer = new("2099-01-01", "current");
        routes.Serve(Primary, other);
        Check(await pricing.CheckAsync() && routes.Calls.Count == 1 && sent[^1].File.SequenceEqual(other) &&
            File.ReadAllBytes(saved).SequenceEqual(good), "An older download ends the check without replacing the newer saved table");
        await pricing.LoadSavedAsync();
        Check(File.Exists(saved) && sent[^1].File.SequenceEqual(good), "A duplicate of the active table remains available at restart");

        reject = true;
        routes.Calls.Clear();
        routes.Map.Remove(Mirror);
        Check(!await pricing.CheckAsync() && routes.Calls.Count == 2 && File.ReadAllBytes(saved).SequenceEqual(good),
            "A signed but invalid table rolls back before the mirror is tried");
        await pricing.LoadSavedAsync();
        Check(!File.Exists(saved), "The engine rejected the saved copy");
        reject = false;
        answer = new("2099-01-01", "current", true);
        Check(await pricing.CheckAsync() && !File.Exists(saved), "The bundled table is already current");
        UpdateFiles.Write(saved, good);
        await pricing.LoadSavedAsync();
        Check(!File.Exists(saved), "A new build removes a saved table it has caught up with");
        int before = sent.Count;
        foreach (var invalid in new[] { forged, oversized })
        {
            UpdateFiles.Write(saved, invalid);
            await pricing.LoadSavedAsync();
            Check(!File.Exists(saved) && sent.Count == before, "Bad saved files are removed before contacting the engine");
        }

        answer = null;
        const string renamed = "https://raw.githubusercontent.com/renamed/table";
        routes.Calls.Clear();
        routes.Redirect(Primary, renamed);
        routes.Serve(renamed, good);
        Check(await pricing.CheckAsync() && routes.Calls.Select(uri => uri.AbsoluteUri).SequenceEqual([Primary, renamed]) &&
            File.ReadAllBytes(saved).SequenceEqual(good), "A same-host redirect works even with the engine stopped");
        answer = new("2099-01-01", "installed");
        await pricing.LoadSavedAsync();
        Check(sent.Count == before + 2 && sent[^1].File.SequenceEqual(good), "The next engine receives the deferred table");
        foreach (string target in new[] { "https://other.test/table", "http://raw.githubusercontent.com/table" })
        {
            routes.Calls.Clear();
            routes.Redirect(Primary, target);
            routes.Serve(target, good);
            Check(!await pricing.CheckAsync() && routes.Calls.Select(uri => uri.AbsoluteUri).SequenceEqual([Primary, Mirror]),
                "A redirect cannot change host or downgrade HTTPS");
        }
        routes.Calls.Clear();
        routes.Redirect(Primary, Primary);
        Check(!await pricing.CheckAsync() && routes.Calls.Count == UpdateFeedClient.MaximumRedirects + 2, "Redirect loops are bounded");
        routes.Map[Primary] = () => new HttpResponseMessage(HttpStatusCode.PartialContent) { Content = new ByteArrayContent(good) };
        var stream = new Paced(new byte[PricingUpdates.MaximumBytes * 2], TimeSpan.Zero);
        routes.Map[Mirror] = () => new HttpResponseMessage(HttpStatusCode.OK) { Content = new StreamContent(stream) };
        Check(!await pricing.CheckAsync() && sent.Count == before + 2 && stream.Received == PricingUpdates.MaximumBytes + 1,
            "A non-200 response fails and an unsized stream stops at the first excess byte");
        await PricingScheduleChecks(key, Path.Combine(root, "schedule"), good);
    }

    private static async Task PricingScheduleChecks(SigningFixture key, string root, byte[] good)
    {
        var clock = DateTimeOffset.FromUnixTimeSeconds(1_800_000_000);
        var state = new WindowsUpdateState(Path.Combine(root, "pricing-schedule.json"));
        state.Write(WindowsUpdateService.LastCheckKey, "1800000000");
        var channel = WindowsUpdateChannel.Production with { PublicKey = key.Public };
        var feed = new Transport(key.Feed());
        var routes = new Routes();
        int sends = 0;
        var pricing = new PricingUpdates(root, (_, _, _) =>
        {
            sends++;
            return Task.FromResult<PricingUpdates.Reply?>(new("2099-01-01", "installed"));
        }, routes, key.Public);
        await using var updates = new WindowsUpdateService(_ => { }, new UpdateFeedClient(channel, "x64", Current, Windows, "en", feed),
            state, () => clock, pricing);
        await updates.InitializeAsync(channel, new WindowsInstallationIdentity(root, Guid.NewGuid()), "en", true, () => { });
        clock += TimeSpan.FromSeconds(59);
        await updates.CheckAutomaticIfDueAsync();
        Check(routes.Calls.Count == 0, "Prices wait one minute from launch");
        clock += TimeSpan.FromSeconds(1);
        await updates.CheckAutomaticIfDueAsync();
        Check(routes.Calls.Count == 2 && feed.Calls.Count == 0 && !updates.CheckFailed && !updates.Status.Busy,
            "A failed pricing check leaves the app schedule and UI alone");
        routes.Serve(Primary, good);
        clock += TimeSpan.FromMinutes(59);
        await updates.CheckAutomaticIfDueAsync();
        Check(routes.Calls.Count == 2, "A failed check waits an hour");
        clock += TimeSpan.FromMinutes(1);
        await updates.CheckAutomaticIfDueAsync();
        Check(routes.Calls.Count == 3 && sends == 1, "Pricing retries independently of the app feed");
        clock += TimeSpan.FromHours(23);
        await updates.CheckAutomaticIfDueAsync();
        Check(routes.Calls.Count == 3 && feed.Calls.Count == 1, "The daily app check cannot advance the price check");
        clock += TimeSpan.FromHours(1);
        await updates.CheckAutomaticIfDueAsync();
        Check(routes.Calls.Count == 4 && sends == 2, "Prices are checked daily after success");
        Check(await updates.SetAutomaticAsync(false), "Automatic checks can be switched off");
        clock += TimeSpan.FromDays(2);
        await updates.CheckAutomaticIfDueAsync();
        await updates.LoadSavedPricingAsync();
        Check(routes.Calls.Count == 4 && feed.Calls.Count == 1 && sends == 3, "With checks off only the saved table reaches the engine");
    }
}
