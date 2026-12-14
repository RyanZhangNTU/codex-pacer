using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using CodexPacer.Windows;

internal static class TaskbarChecks
{
    internal const string Layout = """{"version":1,"leading":["activity"],"trailing":["warnings"],"quotas":{},"warnings":["ssh"]}""";
    private const string First = "quota:00000000-0000-4000-8000-000000000001";
    private const string Second = "quota:00000000-0000-4000-8000-000000000002";
    private const string Third = "quota:00000000-0000-4000-8000-000000000003";

    internal static void Run()
    {
        Codec(); Reminders(); Icons(); Promotion(); Placement(); ClickRace(); IconHost(); RegistrationRecovery();
    }

    private static void Codec()
    {
        var initial = PreferencesCodec.Decode("""{"schemaVersion":2}"""u8);
        Check(!initial.TaskbarMode && initial.TaskbarConfiguration == null, "Existing schema-2 files default to the island");
        var preferences = initial with { TaskbarMode = true, TaskbarConfiguration = Layout, DisplayMode = "floating", IslandExpandMode = "click" };
        byte[] bytes = PreferencesCodec.Encode(preferences);
        var decoded = PreferencesCodec.Decode(bytes);
        var root = JsonNode.Parse(bytes)!.AsObject();
        Check(root["schemaVersion"]!.GetValue<int>() == 2 && root["taskbarMode"]!.GetValue<bool>()
            && root["taskbarConfiguration"]!.GetValue<string>() == Convert.ToBase64String(Encoding.UTF8.GetBytes(Layout))
            && decoded.TaskbarMode && decoded.TaskbarConfiguration == Layout && decoded.DisplayMode == "floating", "Taskbar preferences round trip as schema-2 data");
        var payload = PreferencesAcknowledgement.Payload(decoded);
        Check(!payload.ContainsKey("taskbarMode") && !payload.ContainsKey("taskbarConfiguration"), "The acknowledgement omits both taskbar keys");
        foreach (JsonNode damaged in new JsonNode[] { new JsonObject(), JsonValue.Create("@")!, JsonValue.Create(Convert.ToBase64String("{}"u8))!,
            JsonValue.Create(Convert.ToBase64String(Encoding.UTF8.GetBytes(Layout.PadRight(CompactBarSettings.ByteLimit + 1))))! })
        {
            root["taskbarConfiguration"] = damaged;
            decoded = PreferencesCodec.Decode(JsonSerializer.SerializeToUtf8Bytes(root));
            Check(decoded.TaskbarConfiguration == null && decoded.TaskbarMode && decoded.IslandExpandMode == "click", "A damaged taskbar layout leaves the other preferences readable");
        }
        string endpoint = Layout.PadRight(CompactBarSettings.ByteLimit);
        Check(PreferencesCodec.Decode(PreferencesCodec.Encode(preferences with { TaskbarConfiguration = endpoint })).TaskbarConfiguration == endpoint,
            "The taskbar layout accepts the full compact configuration byte limit");

        // Present these values as unknown root keys, as the previous property list did.
        root = JsonNode.Parse(bytes)!.AsObject();
        root["future.mode"] = root["taskbarMode"]!.DeepClone(); root.Remove("taskbarMode");
        root["future.configuration"] = root["taskbarConfiguration"]!.DeepClone(); root.Remove("taskbarConfiguration");
        byte[] oldInput = JsonSerializer.SerializeToUtf8Bytes(root);
        var oldView = PreferencesCodec.Decode(oldInput);
        var rewritten = JsonNode.Parse(PreferencesCodec.Encode(oldView with { RetentionMinutes = 60 }, oldInput))!.AsObject();
        Check(oldView.IsValid && !oldView.TaskbarMode && oldView.TaskbarConfiguration == null && oldView.DisplayMode == "floating"
            && JsonNode.DeepEquals(root["future.mode"], rewritten["future.mode"]) && JsonNode.DeepEquals(root["future.configuration"], rewritten["future.configuration"]),
            "The schema-2 known-property decode and original-object encode preserve unknown settings through an edit");
    }

    private static void Reminders()
    {
        static void Expect(DesktopPreferences preferences, bool placed, string[] kinds)
        {
            var reminders = JsonSerializer.SerializeToElement(preferences.EngineConfiguration()).GetProperty("reminderSettings");
            Check(reminders.GetProperty("warningsOnBar").GetBoolean() == placed
                && reminders.GetProperty("warnings").EnumerateArray().Select(kind => kind.GetString()).SequenceEqual(kinds),
                "The engine receives warning placement and kinds from the active layout");
        }
        const string hidden = """{"version":1,"leading":["activity"],"trailing":[],"quotas":{},"warnings":["budget"]}""";
        var island = new DesktopPreferences { CompactBarConfiguration = hidden, WarningKinds = ["budget"], TaskbarConfiguration = Layout };
        Expect(new(), true, DesktopPreferences.WarningChoices);
        Expect(island, false, ["budget"]);
        Expect(island with { TaskbarMode = true }, true, ["ssh"]);
        Expect(island with { TaskbarMode = true, TaskbarConfiguration = null }, true, DesktopPreferences.WarningChoices);
        Expect(new() { TaskbarMode = true, TaskbarConfiguration = hidden }, false, ["budget"]);
    }

    private static void Icons()
    {
        Check(new[] { "activity", "warnings", First }.All(TaskbarLayout.Allowed)
            && !new[] { "status", "tps", "firstOutput", "priceClock", "quotaComponent", "quota:broken" }.Any(TaskbarLayout.Allowed), "Only taskbar components are allowed");
        Check(CompactBarSettings.Read(Layout) is { SeparateIcons: false }, "Older layouts default to one icon");
        var json = JsonNode.Parse(Layout)!.AsObject();
        foreach (string encoded in new[] { "null", "\"future\"", "\"Separate\"", "42", "{}", "[]", "\"single\"", "\"separate\"" })
        {
            json["icons"] = JsonNode.Parse(encoded);
            Check(CompactBarSettings.Read(json.ToJsonString()) is { } parsed && parsed.SeparateIcons == (encoded == "\"separate\""),
                "Only the exact separate choice opts into several icons");
        }
        var quiet = new EngineHeader(0, null, new Dictionary<string, int>(), null, null, null, false);
        var running = quiet with { ActiveCount = 1 };
        EngineHeader[] busy = [running, quiet with { Attention = "approval" }, quiet with { Ending = "checkmark.circle" }];
        string[] ids = [First, Second, Third];
        var quota = new CompactQuotaSettings(new("codex", "7d"), null, "numberOnly", "remaining", "second");
        for (int count = 0; count <= ids.Length; count++)
        foreach (bool badge in new[] { false, true })
        {
            var leading = badge ? new[] { "activity" }.Concat(ids.Take(1).Take(count)).ToArray() : ids.Take(1).Take(count).ToArray();
            var trailing = ids.Take(count).Skip(1).Append("warnings").ToArray();
            var settings = new CompactBarSettings(1, leading, trailing, ["ssh"], ids.Take(count).ToDictionary(id => id, _ => quota), null, default, null);
            var separate = settings with { Icons = "separate" };
            var logo = new TaskbarIcon(TaskbarLayout.PrimaryUid, TaskbarFaceKind.Logo, null);
            var activity = new TaskbarIcon(TaskbarLayout.PrimaryUid, TaskbarFaceKind.Activity, "activity");
            var fallback = badge ? activity : logo;
            var idle = count > 0 ? new TaskbarIcon(TaskbarLayout.PrimaryUid, TaskbarFaceKind.Quota, First) : fallback;
            Check(TaskbarLayout.Icons(settings, quiet).Single() == idle && TaskbarLayout.Icons(settings).Single() == idle,
                "One idle icon shows the first quota, the placed activity badge or the logo");
            var all = TaskbarLayout.Icons(separate, quiet);
            Check(all.Length == Math.Max(1, count + (badge ? 1 : 0)) && all[0] == (badge ? activity : idle)
                && all.Where(icon => icon.Face == TaskbarFaceKind.Quota).Select(icon => icon.ComponentId).SequenceEqual(ids.Take(count)),
                "Separate icons put activity first and keep every quota in lane order");
            Check(all.All(icon => icon.Uid is > 0 and <= ushort.MaxValue) && all.Select(icon => icon.Uid).Distinct().Count() == all.Length
                && all.SequenceEqual(TaskbarLayout.Icons(separate)), "Settings alone yield the same distinct 16-bit IDs for promotion");
            foreach (var header in busy)
            {
                var live = badge ? activity : idle;
                Check(TaskbarLayout.Icons(settings, header, true).Single() == (live with { WarningDot = true }),
                    "Running tasks, attention and endings take the single icon only with activity placed");
                var active = TaskbarLayout.Icons(separate, header, true);
                Check(active[0] == (all[0] with { WarningDot = true }) && active.Skip(1).SequenceEqual(all.Skip(1)),
                    "Separate faces and IDs stay in place and only the first icon gets the dot");
            }
            foreach (var layout in new[] { settings, separate })
            {
                var withoutWarnings = layout with { Trailing = trailing.Where(id => id != "warnings").ToArray() };
                Check(TaskbarLayout.Icons(withoutWarnings, quiet, true).SequenceEqual(TaskbarLayout.Icons(layout, quiet)),
                    "Removing warnings leaves the idle icons intact, including the empty layout's logo");
            }
            var none = new HashSet<string>();
            Check(TaskbarLayout.Icons(settings, quiet, true, none).Single() == (fallback with { WarningDot = true })
                && TaskbarLayout.Icons(separate, quiet, false, none).SequenceEqual(all),
                "Without visible readings one icon falls back to activity or the logo, and separate quotas keep their IDs");
            if (count == 3)
            {
                var visible = new HashSet<string> { Third, Second };
                Check(TaskbarLayout.Icons(settings, quiet, false, visible).Single() == (idle with { ComponentId = Second })
                    && TaskbarLayout.Icons(separate, quiet, false, visible).SequenceEqual(all),
                    "One icon skips a hidden leading quota in layout order, separate icons keep it");
                var reordered = TaskbarLayout.Icons(separate with { Trailing = [Third, Second, "warnings"] });
                Check(reordered[^2] == all[^1] && reordered[^1] == all[^2] && reordered[0] == all[0],
                    "Reordering quota icons preserves their UUID-based IDs");
                if (badge)
                {
                    var moved = TaskbarLayout.Icons(separate with { Leading = [Second, First], Trailing = ["activity", Third, "warnings"] });
                    Check(all[1].Uid == 15778 && moved.SequenceEqual([activity, all[2], all[1], all[3]]),
                        "With activity placed even the first quota keeps its UUID hash when other items move");
                }
            }
        }
        var standard = new CompactBarSettings(1, ["activity", "tps", First], ["warnings", Second, "priceClock"],
            ["ssh"], new() { [First] = quota, [Second] = quota }, new(true, true), JsonSerializer.SerializeToElement(new { }), "stage", "separate");
        string standardJson = JsonSerializer.Serialize(standard, PreferencesCodec.Json);
        var filtered = CompactBarSettings.Read(TaskbarLayout.FilterConfiguration(standardJson))!;
        Check(filtered.SeparateIcons && filtered.Leading.SequenceEqual(["activity", First]) && filtered.Trailing.SequenceEqual(["warnings", Second])
            && filtered.Quotas.Keys.ToHashSet().SetEquals([First, Second]), "A saved taskbar layout drops what a tray icon cannot draw and keeps the rest in order");
        foreach (bool leading in new[] { false, true })
        {
            string[] row = standard.Leading.Concat(standard.Trailing).ToArray();
            var single = standard with { Leading = leading ? row : [], Trailing = leading ? [] : row };
            var saved = CompactBarSettings.Read(TaskbarLayout.FilterConfiguration(JsonSerializer.Serialize(single, PreferencesCodec.Json)))!;
            Check(saved.Leading.Concat(saved.Trailing).SequenceEqual(filtered.Leading.Concat(filtered.Trailing))
                && TaskbarLayout.Icons(saved, running, true).SequenceEqual(TaskbarLayout.Icons(filtered, running, true)),
                "Filtering and tray order are the same with either single lane or both lanes");
        }
        Check(CompactBarSettings.Read(TaskbarLayout.RingConfiguration(standardJson))!.Quotas[First].Show == "ringAndNumber"
            && filtered.Quotas[First].Show == "numberOnly", "Ring drawing leaves the saved Show choice intact");
        Check(!TaskbarLayout.Icons(filtered with { Trailing = [] }, running, true)[0].WarningDot, "A removed warnings component leaves off the dot");
    }

    private static void Placement()
    {
        var bottom = new MotionBounds(0, 960, 1600, 40);
        var bottomWork = new ScreenRectangle(0, 0, 1600, 960);
        Check(TaskbarPanelPlacement.Frame(new(1100, 968, 20, 20), IslandEdge.Bottom, bottom, bottomWork, 400, 300, 1)
            == new MotionBounds(910, 648, 400, 300), "Bottom taskbar centers the panel 12 pixels above its edge");
        Check(TaskbarPanelPlacement.Frame(new(1100, 8, 20, 20), IslandEdge.Top, new(0, 0, 1600, 40), new(0, 40, 1600, 1000), 400, 300, 1)
            == new MotionBounds(910, 52, 400, 300), "Top taskbar centers the panel below its edge");
        Check(TaskbarPanelPlacement.Frame(new(10, 600, 20, 20), IslandEdge.Left, new(0, 0, 48, 1000), new(48, 0, 1600, 1000), 400, 300, 1)
            == new MotionBounds(60, 460, 400, 300), "Left taskbar centers the panel vertically to its right");
        Check(TaskbarPanelPlacement.Frame(new(1560, 600, 20, 20), IslandEdge.Right, new(1552, 0, 48, 1000), new(0, 0, 1552, 1000), 400, 300, 1)
            == new MotionBounds(1140, 460, 400, 300), "Right taskbar centers the panel vertically to its left");
        Check(TaskbarPanelPlacement.Frame(new(0, 968, 16, 16), IslandEdge.Bottom, bottom, bottomWork, 400, 300, 1).X == 12,
            "A corner icon clamps to the work-area inset");
        Check(TaskbarPanelPlacement.Frame(new(900, 960, 24, 40), IslandEdge.Bottom, bottom, bottomWork, 400, 300, 1).X == 712,
            "A hidden icon anchors to the center of the chevron rectangle supplied by Explorer");
        Check(TaskbarPanelPlacement.Frame(new(-200, 1150, 30, 30), IslandEdge.Bottom, new(-2560, 1140, 2560, 60),
            new(-2560, -200, 0, 1140), 400, 300, 1.5) == new MotionBounds(-612, 678, 600, 450),
            "A 150-percent monitor at a negative origin scales the size and retains the physical inset");
        Check(TaskbarPanelPlacement.Frame(new(900, 960, 24, 40), IslandEdge.Bottom, bottom, bottomWork, 2000, 2000, 1)
            == new MotionBounds(12, 12, 1576, 936), "An oversized panel fits inside the available work area");
    }

    private static void ClickRace()
    {
        Check(!TaskbarPanelPlacement.ConsumesClick(null, 1000) && !TaskbarPanelPlacement.ConsumesClick(1000, 999),
            "A click needs an earlier deactivation-close to be consumed");
        Check(TaskbarPanelPlacement.ConsumesClick(1000, 1000) && TaskbarPanelPlacement.ConsumesClick(1000, 1400)
            && !TaskbarPanelPlacement.ConsumesClick(1000, 1401), "The click race includes the 400 ms boundary");
    }

    private static void IconHost()
    {
        var calls = new List<(TrayCommand Command, uint Uid, IntPtr Icon)>();
        var destroyed = new List<IntPtr>();
        int created = 0;
        bool failModify = false;
        using var host = new TrayIconSet((command, uid, handle) =>
        {
            calls.Add((command, uid, handle));
            return command != TrayCommand.Modify || !failModify;
        }, destroyed.Add);
        TrayImage Image(uint uid, string face) => new(uid, face, () => new IntPtr(++created));
        var plain = Image(1, "plain");
        host.Update([plain]);
        Check(host.RegisteredIds.SequenceEqual([1u]) &&
            calls.SequenceEqual([(TrayCommand.Add, 1u, new IntPtr(1)), (TrayCommand.SetVersion, 1u, IntPtr.Zero)]),
            "Island mode registers only the original artwork and sets the callback version");

        var quota = new CompactQuotaSettings(new("codex", "7d"), null, "ringOnly", "remaining", "first");
        var layout = new CompactBarSettings(1, ["activity", First], [Second], [],
            new() { [First] = quota, [Second] = quota }, null, default, null, "separate");
        var faces = TaskbarLayout.Icons(layout);
        var images = faces.Select(icon => Image(icon.Uid, icon.Face.ToString())).ToArray();
        calls.Clear(); host.Update(images);
        Check(host.RegisteredIds.SequenceEqual(faces.Select(icon => icon.Uid)) &&
            calls.Select(call => (call.Command, call.Uid)).SequenceEqual(new[] { (TrayCommand.Modify, 1u) }
                .Concat(faces.Skip(1).SelectMany(icon => new[] { (TrayCommand.Add, icon.Uid), (TrayCommand.SetVersion, icon.Uid) }))) &&
            destroyed.SequenceEqual([new IntPtr(1)]), "Taskbar modifies icon 1, adds the quota IDs and releases the original HICON");
        calls.Clear(); host.Update(images);
        Check(calls.Count == 0 && created == 4, "Unchanged signatures do not create images or call NIM_MODIFY");
        failModify = true;
        host.Update([Image(1, "progress"), .. images.Skip(1)]);
        failModify = false;
        Check(destroyed.SequenceEqual([new IntPtr(1), new IntPtr(5)]), "A rejected replacement releases only its new handle");
        calls.Clear();
        host.Update([images[0], images[2], images[1]]);
        Check(calls.Count == 0 && host.RegisteredIds.SequenceEqual([1u, images[2].Uid, images[1].Uid]),
            "Moving quotas keeps the same tray registrations");
        host.ExplorerRestarted();
        Check(calls.Select(call => call.Command).SequenceEqual(faces.SelectMany(_ => new[] { TrayCommand.Add, TrayCommand.SetVersion }))
            && calls.Where(call => call.Command == TrayCommand.Add).Select(call => call.Uid).SequenceEqual(host.RegisteredIds)
            && calls[0].Icon == new IntPtr(2) && created == 5, "Explorer restart re-adds the retained handles and versions in layout order");
        calls.Clear(); host.Update([plain]);
        Check(calls.Select(call => (call.Command, call.Uid)).SequenceEqual(faces.Skip(1).Select(icon => (TrayCommand.Delete, icon.Uid))
            .Append((TrayCommand.Modify, 1u))) && destroyed.OrderBy(handle => handle.ToInt64()).SequenceEqual(Enumerable.Range(1, 5).Select(i => new IntPtr(i))),
            "Leaving Taskbar deletes extras and restores the original artwork");
        calls.Clear(); host.Dispose();
        Check(calls.SequenceEqual([(TrayCommand.Delete, 1u, IntPtr.Zero)]) && destroyed[^1] == new IntPtr(6),
            "Exit deletes the remaining icon and frees its handle");
    }

    private static void RegistrationRecovery()
    {
        var calls = new List<(TrayCommand Command, IntPtr Handle)>();
        bool present = false;
        using var host = new TrayIconSet((command, _, handle) =>
        {
            calls.Add((command, handle));
            if (command == TrayCommand.Add && !present) { present = true; return true; }
            return present && command is TrayCommand.Modify or TrayCommand.SetVersion;
        }, _ => { });
        void Recovered(int handle)
        {
            Check(host.Contains(1) && host.RegisteredIds.SequenceEqual([1u]) && calls.SequenceEqual([
                (TrayCommand.Add, new IntPtr(handle)), (TrayCommand.Modify, new IntPtr(handle)), (TrayCommand.SetVersion, IntPtr.Zero)]),
                "An ID still owned by Explorer accepts the same handle via MODIFY and keeps version 4 callbacks");
        }
        var first = new TrayImage(1, "first", () => new IntPtr(1));
        host.Update([first]);
        calls.Clear(); host.ExplorerRestarted(); Recovered(1);
        calls.Clear(); host.Update([first]);
        Check(calls.Count == 0, "A recovered registration does not keep retrying ADD");
        host.Update([]);
        Check(calls.SequenceEqual([(TrayCommand.Delete, IntPtr.Zero)]) && !host.Contains(1) && present,
            "A rejected delete leaves the ID in Explorer");
        calls.Clear(); host.Update([new(1, "second", () => new IntPtr(2))]); Recovered(2);
    }

    private static void Promotion()
    {
        const string exe = @"C:\Synthetic\Pacer.exe";
        var source = new RegistryFixture();
        var posted = new Queue<Action>();
        using var promotion = new TrayIconPromotion(posted.Enqueue, source, exe);
        uint[] icons = [1, 2];
        promotion.SetIcons(icons);
        int changes = 0, observed = 0; promotion.Changed += () => changes++;
        void Expect(TrayIconVisibility expected, IReadOnlyList<TrayIconRegistryEntry>? entries)
        {
            source.Entries = entries; source.Signal!();
            var previous = promotion.Visibility;
            Check(changes == observed, "The registry callback waits for UI dispatch");
            posted.Dequeue()();
            Check(promotion.Visibility == expected && changes == observed + (previous == expected ? 0 : 1), "A registry signal publishes changed visibility on the UI callback");
            observed = changes;
        }
        Expect(TrayIconVisibility.Unknown, null);
        Expect(TrayIconVisibility.Unknown, []);
        Expect(TrayIconVisibility.Unknown, [new(exe, 1, 1), new(@"C:\Other\Pacer.exe", 2, 0)]);
        Expect(TrayIconVisibility.Promoted, [new(exe.ToUpperInvariant(), 1, 1), new(exe, 2, 1)]);
        Expect(TrayIconVisibility.Hidden, [new(exe, 1, 1), new(exe, 2, 0)]);
        Expect(TrayIconVisibility.Hidden, [new(exe, 1, null)]);
        source.Entries = []; source.Signal!(); promotion.Dispose();
        posted.Dequeue()();
        Check(source.Disposed && changes == 2 && promotion.Visibility == TrayIconVisibility.Hidden, "Disposal cancels the watch and ignores a queued callback");

        // Before Explorer writes a record, the icons' shell rectangles decide.
        var placed = new System.Collections.Concurrent.BlockingCollection<Action>();
        var answer = TrayIconVisibility.Hidden;
        var probed = new List<uint[]>();
        var fallback = new RegistryFixture();
        using var watched = new TrayIconPromotion(placed.Add, fallback, exe, ids => { lock (probed) probed.Add(ids); return answer; });
        watched.SetIcons([1]);
        void Settle(TrayIconVisibility expected, string message)
        {
            var deadline = DateTime.UtcNow.AddSeconds(20);
            while (watched.Visibility != expected && placed.TryTake(out var next, deadline - DateTime.UtcNow)) next();
            Check(watched.Visibility == expected, message);
        }
        Settle(TrayIconVisibility.Hidden, "Without a registry record, an icon placed behind the overflow button is hidden");
        answer = TrayIconVisibility.Promoted; fallback.Entries = []; fallback.Signal!();
        Settle(TrayIconVisibility.Promoted, "A later probe replaces the earlier answer");
        int before; lock (probed) before = probed.Count;
        fallback.Entries = [new(exe, 1, 0)]; fallback.Signal!();
        Settle(TrayIconVisibility.Hidden, "A registry record wins over the placement probe");
        lock (probed) Check(probed.Count == before, "A registry answer needs no probe");

        ScreenRectangle chevron = new(3263, 2088, 3311, 2160), item = new(3311, 2088, 3359, 2160), clock = new(3713, 2088, 3816, 2160);
        (string, ScreenRectangle)[] buttons = [("SystemTrayIcon", chevron), ("NotifyItemIcon", item), ("SystemTrayIcon", clock)];
        Check(TrayIconPromotion.Classify([chevron], buttons) == TrayIconVisibility.Hidden
            && TrayIconPromotion.Classify([item], buttons) == TrayIconVisibility.Promoted
            && TrayIconPromotion.Classify([item, chevron], buttons) == TrayIconVisibility.Hidden
            && TrayIconPromotion.Classify([new(100, 100, 148, 172)], buttons) == TrayIconVisibility.Unknown
            && TrayIconPromotion.Classify([], buttons) == TrayIconVisibility.Unknown,
            "Placement classifies the overflow button as hidden and a taskbar button as promoted");
    }

    private sealed class RegistryFixture : ITrayIconPromotionSource, IDisposable
    {
        internal IReadOnlyList<TrayIconRegistryEntry>? Entries;
        internal Action? Signal;
        internal bool Disposed;
        public IReadOnlyList<TrayIconRegistryEntry>? Read() => Entries;
        public IDisposable Watch(Action read) { Signal = read; return this; }
        public void Dispose() { Disposed = true; Signal = null; }
    }

    private static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
}
