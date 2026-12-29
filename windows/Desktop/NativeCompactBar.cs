using System;
using System.Linq;
using System.Collections.Generic;
using System.Text.Json;
using System.Threading.Tasks;

namespace CodexPacer.Windows;

internal sealed record CompactEdit(string Kind, string? Component = null, string? Lane = null, string? Before = null, int? Offset = null, string? Field = null, string? Value = null);
// StripUnit is the engine's unit (percent or currency, including any scale), drawn under StripText.
internal sealed record CompactEntry(string Provider, string Text, string StripText, bool Dimmed, double? Value = null, bool? Low = null, string? StripUnit = null,
    CompactReadingId? Reading = null);
internal sealed record CompactRing(string Provider, double? Remaining, bool Dimmed, double? Time = null, bool? Low = null,
    bool? Exhausted = null, string? Window = null, CompactReadingId? Reading = null);
internal sealed record CompactQuotaDrawing(CompactRing[] Rings, string? RingStyle, CompactReadingId[]? DimOrder);
internal sealed record CompactQuotaService(string Provider, string Name, bool Enabled, bool Windowed, string[] Periods);
internal sealed record CompactComponent(string Id, string Label, string ShortLabel, string Detail, string Symbol, string HideLabel,
    bool Available, bool Shown, bool Visible, bool StripEligible, string? Text, string? StripText,
    string? Unit, string? StripUnit, string Help, string Accessibility, CompactEntry[] Entries,
    string? Tone = null, double? MaxWidth = null, CompactQuotaDrawing? Quota = null);
internal sealed record CompactGroup(string Id, string Label, string[] Components);
internal sealed record CompactLanes(string[] Leading, string[] Trailing);
// Points for one bar size, from Core's CompactBarMetrics.
internal sealed record CompactMetrics(double Scale, double Height, double StripWidth, double Inset, double Gap, double LaneGap,
    double Divider, double Value, double Unit, double Status, double Badge, double Gauge, double Warning, double StripValue,
    double StripUnit, double StripInset, double StripGap, double Shoulder, double Radius)
{
    internal static CompactMetrics Standard { get; } = new(1, 36, 32, 13, 8, 16, 14, 13, 10, 12.5, 22, 20, 15, 11.5, 9, 10, 8, 8, 19);
}
internal sealed record CompactProjection(int Version, string[] Warnings,
    string[] EditorLeading, string[] EditorTrailing, string[] Leading, string[] Trailing,
    CompactComponent[] Components, CompactGroup[] Groups, bool SingleTaskCount, CompactMetrics? Metrics,
    bool? SingleTaskPercent, CompactLanes? StripLanes, string? ConfigurationJSON, string? AddedQuota, CompactQuotaService[] QuotaServices)
{
    internal CompactComponent[]? TaskbarRingComponents { get; init; }
    private CompactBarSettings? settings;
    internal CompactBarSettings? Settings => settings ??= CompactBarSettings.Read(ConfigurationJSON);
    private CompactChoices? choices;
    internal CompactChoices Choices => choices ??= Settings?.Choices ?? CompactChoices.Default;
    internal CompactMetrics Sizes => Metrics ?? CompactMetrics.Standard;
    internal string[] QuotaIds => EditorLeading.Concat(EditorTrailing).Where(id => id.StartsWith("quota:", StringComparison.Ordinal)).ToArray();
    internal HashSet<string> VisibleQuotaIds => Components.Where(item => item.Visible && item.Id.StartsWith("quota:", StringComparison.Ordinal))
        .Select(item => item.Id).ToHashSet();
    internal string? DeepSeekRing => QuotaIds.FirstOrDefault(id => Settings?.Quotas.GetValueOrDefault(id) is { Show: not "numberOnly" } quota
        && (quota.First.Provider == "deepseek" || quota.Second?.Provider == "deepseek"));
    internal DesktopPreferences Apply(DesktopPreferences p, bool taskbar = false) => taskbar
        ? p.TaskbarConfiguration == ConfigurationJSON ? p : p with { TaskbarConfiguration = ConfigurationJSON }
        : p.CompactBarConfiguration == ConfigurationJSON ? p : p with { CompactBarConfiguration = ConfigurationJSON, WarningKinds = Warnings };
}

internal sealed class NativeCompactBar
{
    private static readonly Lazy<NativeCompactBar> SharedValue = new(() => new(""));
    private static readonly Lazy<NativeCompactBar> TaskbarValue = new(() => new("", taskbar: true));
    private readonly bool taskbar;
    private readonly System.Collections.Generic.Dictionary<string, CompactProjection> previous = new();
    private CompactProjection? lastCached;
    private (CompactProjection Base, CompactComponent[]? Rings, CompactProjection Layout)? lastTaskbar;
    /// The last read returned Empty only because its projection has not arrived yet.
    internal bool LastPending { get; private set; }
    private EngineClient? previousClient;
    internal static NativeCompactBar Shared => SharedValue.Value;
    internal static NativeCompactBar Taskbar => TaskbarValue.Value;
    internal bool HasFailure => ShellProjection.HasFailure("projectCompactBar", taskbar ? "taskbar" : "")
        || taskbar && ShellProjection.HasFailure("projectCompactBar", TaskbarDefaultScope);
    internal NativeCompactBar(string directory, bool taskbar = false) { this.taskbar = taskbar; }
    private static CompactProjection Empty { get; } = new(1, [], [], [], [], [], [], [], false, null, null, null, null, null, []);
    private static bool Valid(CompactProjection value) => value is { Version: 1, Settings: not null, Components: not null, Groups: not null,
            Warnings: not null, QuotaServices: not null, StripLanes: not null }
        && value.Components.Length <= CompactBarSettings.MaximumQuotas + value.Groups.Sum(group => group.Components.Length)
        && ValidLanes(value.Leading, value.Trailing, value.Components.Length)
        && ValidLanes(value.EditorLeading, value.EditorTrailing, value.Components.Length)
        && ValidLanes(value.StripLanes.Leading, value.StripLanes.Trailing, value.Components.Length);
    private static bool ValidLanes(string[]? leading, string[]? trailing, int count)
        => leading != null && trailing != null && leading.Length <= count && trailing.Length <= count;
    private static object Input(DesktopPreferences p, string language, string[] providers, JsonElement? context,
        bool attached, bool strip, CompactEdit? action) => new { compact = CompactBarSettings.Request(p, language, providers, context, attached, strip, action) };
    internal CompactProjection Read(DesktopPreferences preferences, string language, string[] providers, JsonElement? context = null,
        bool attached = false, bool strip = false, PreferencesSession? session = null)
    {
        LastPending = false;
        string? saved = taskbar ? preferences.TaskbarConfiguration : preferences.CompactBarConfiguration;
        if (taskbar)
        {
            attached = strip = false;
            var request = TaskbarRequest(preferences);
            if (request.CompactBarConfiguration == null)
            {
                var fresh = FreshTaskbar(language, providers);
                if (fresh == null) return Empty;
                request = request with { CompactBarConfiguration = fresh };
            }
            preferences = request;
        }
        var value = ReadProjection(Input(preferences, language, providers, context, attached, strip, null));
        if (ReferenceEquals(value, Empty)) return Empty;
        // Unsaved defaults follow the services enabled during welcome. Only the island imports 4.10.0 settings.
        if (session != null && context.HasValue && value.ConfigurationJSON is { } projected && saved != projected
            && (saved != null || !taskbar && CompactBarSettings.HasLegacy(preferences)))
            _ = session.SaveCompactProjectionAsync(saved, projected, value.Warnings, taskbar);
        if (!taskbar) return value;
        CompactComponent[]? ringComponents = null;
        if (NeedsTaskbarRings(value))
        {
            var rings = preferences with { CompactBarConfiguration = TaskbarLayout.RingConfiguration(value.ConfigurationJSON!) };
            var drawing = ReadProjection(Input(rings, language, providers, context, attached, strip, null));
            if (!ReferenceEquals(drawing, Empty)) ringComponents = drawing.Components;
        }
        if (lastTaskbar is { } known && ReferenceEquals(known.Base, value) && ReferenceEquals(known.Rings, ringComponents)) return known.Layout;
        var filtered = FilterTaskbar(value, ringComponents);
        lastTaskbar = (value, ringComponents, filtered); return filtered;
    }

    private CompactProjection ReadProjection(object input)
    {
        var state = ShellProjection.Read<CompactProjection>("projectCompactBar", input, out var encoded, Valid, taskbar ? "taskbar" : "");
        // Only a clock tick may reuse the previous display while a query is pending.
        // Provider, source values, options and language remain part of the key.
        if (!ReferenceEquals(previousClient, ShellProjection.Client)) { previous.Clear(); lastCached = null; lastTaskbar = null; previousClient = ShellProjection.Client; }
        if (state.Value is { } value)
        {
            if (!ReferenceEquals(lastCached, value))
            {
                if (previous.Count >= 32) previous.Clear();
                previous[ProjectionWithoutClock(encoded)] = value; lastCached = value;
            }
            return value;
        }
        if (state.Pending && previous.Count > 0 && previous.TryGetValue(ProjectionWithoutClock(encoded), out var known)) return known;
        LastPending = state.Pending; return Empty;
    }

    private static DesktopPreferences TaskbarRequest(DesktopPreferences preferences) => new()
    {
        CompactBarConfiguration = CompactBarSettings.Read(preferences.TaskbarConfiguration) != null
            ? TaskbarLayout.FilterConfiguration(preferences.TaskbarConfiguration!) : null
    };

    private const string TaskbarDefaultScope = "taskbar.default";
    /// Without a saved layout the engine starts the taskbar from Core's menu bar default: the activity
    /// badge, the first quota component the island's default would have (none with no service on) and warnings.
    private static object DefaultTaskbarInput(string language, string[] providers) =>
        new { compact = CompactBarSettings.Request(new(), language, providers, null, false, false, null), taskbar = true };
    private string? FreshTaskbar(string language, string[] providers)
    {
        var result = ShellProjection.Read<CompactProjection>("projectCompactBar",
            DefaultTaskbarInput(language, providers), out _, Valid, TaskbarDefaultScope);
        LastPending = result.Pending;
        return result.Value?.ConfigurationJSON;
    }

    private static async Task<string> FreshTaskbarAsync(string language, string[] providers) =>
        (await ShellProjection.QueryAsync<CompactProjection>("projectCompactBar",
            DefaultTaskbarInput(language, providers), Valid, TaskbarDefaultScope)).ConfigurationJSON!;

    private static bool NeedsTaskbarRings(CompactProjection value) => value.Settings!.Quotas.Values.Any(quota => quota.Show == "numberOnly");
    private static CompactProjection FilterTaskbar(CompactProjection value, CompactComponent[]? rings = null)
    {
        static string[] Items(string[] ids) => ids.Where(TaskbarLayout.Allowed).ToArray();
        return value with
        {
            EditorLeading = Items(value.EditorLeading), EditorTrailing = Items(value.EditorTrailing),
            Leading = Items(value.Leading), Trailing = Items(value.Trailing),
            StripLanes = value.StripLanes is { } strip ? new(Items(strip.Leading), Items(strip.Trailing)) : null,
            Components = value.Components.Where(component => TaskbarLayout.Allowed(component.Id)).ToArray(),
            Groups = value.Groups.Select(group => group with { Components = group.Components.Where(id => id == "quotaComponent" || TaskbarLayout.Allowed(id)).ToArray() })
                .Where(group => group.Components.Length > 0).ToArray(),
            TaskbarRingComponents = rings?.Where(component => component.Quota != null).ToArray()
        };
    }

    private static string ProjectionWithoutClock(JsonElement input)
    {
        if (!input.GetProperty("compact").TryGetProperty("context", out var context) || context.ValueKind != JsonValueKind.Object ||
            !context.TryGetProperty("now", out _)) return input.GetRawText();
        // The context is an already serialized object. Skip the reference
        // clock without building a second graph or reserializing the request.
        using var bytes = new System.IO.MemoryStream();
        using (var writer = new Utf8JsonWriter(bytes))
        {
            writer.WriteStartObject();
            foreach (var property in input.GetProperty("compact").EnumerateObject())
            {
                if (!property.NameEquals("context")) { property.WriteTo(writer); continue; }
                writer.WriteStartObject("context");
                foreach (var item in context.EnumerateObject())
                    if (!item.NameEquals("now")) item.WriteTo(writer);
                writer.WriteEndObject();
            }
            writer.WriteEndObject();
        }
        return System.Text.Encoding.UTF8.GetString(bytes.GetBuffer(), 0, checked((int)bytes.Length));
    }
    internal async Task<CompactProjection> ReadAsync(DesktopPreferences preferences, string language, string[] providers,
        JsonElement? context = null, bool attached = false, bool strip = false, CompactEdit? action = null)
    {
        if (taskbar)
        {
            attached = strip = false;
            if (action is { Kind: "show" or "move", Component: { } id } && !TaskbarLayout.Allowed(id))
                throw new System.IO.InvalidDataException("Invalid taskbar component.");
            preferences = TaskbarRequest(preferences);
            if (action?.Kind == "restore") { preferences = new(); action = null; }
            if (preferences.CompactBarConfiguration == null)
                preferences = preferences with { CompactBarConfiguration = await FreshTaskbarAsync(language, providers) };
        }
        var input = Input(preferences, language, providers, context, attached, strip, action);
        if (action == null)
        {
            var read = await ShellProjection.QueryAsync<CompactProjection>("projectCompactBar", input, Valid, taskbar ? "taskbar" : "");
            if (!taskbar) return read;
            CompactComponent[]? rings = null;
            if (NeedsTaskbarRings(read))
            {
                var request = preferences with { CompactBarConfiguration = TaskbarLayout.RingConfiguration(read.ConfigurationJSON!) };
                var drawing = await ShellProjection.QueryAsync<CompactProjection>("projectCompactBar",
                    Input(request, language, providers, context, attached, strip, null), Valid, "taskbar");
                rings = drawing.Components;
            }
            return FilterTaskbar(read, rings);
        }
        // addQuota allocates a new ID even when the bar has returned to a previous configuration.
        var engine = ShellProjection.Client ?? throw new System.IO.IOException("The presentation engine is unavailable.");
        var result = await engine.QueryAsync<CompactProjection>("projectCompactBar", new { shell = input }, ShellProjection.RequestTimeout);
        if (!Valid(result)) throw new System.IO.InvalidDataException("Invalid compact bar projection.");
        if (!taskbar) return result;
        return FilterTaskbar(result);
    }
    internal async Task<DesktopPreferences> EditAsync(DesktopPreferences preferences, string language, string[] providers, CompactEdit action)
    {
        var value = await ReadAsync(preferences, language, providers, ShellProjection.Client?.LatestSnapshot?.CompactContext, action: action);
        return value.Apply(preferences, taskbar);
    }
    internal static string[] Providers(DesktopPreferences preferences, EngineSnapshot? snapshot)
    {
        var model = snapshot ?? ShellProjection.Client?.LatestSnapshot;
        return ModuleIds.EnabledBalanceProviders(model);
    }
}
