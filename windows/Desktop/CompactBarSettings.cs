using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace CodexPacer.Windows;

internal sealed record CompactServiceSelection(string Provider, string Period);
internal sealed record CompactQuotaSettings(CompactServiceSelection First, CompactServiceSelection? Second,
    string Show, string Number, string NumberFrom);
internal sealed record CompactSharedSettings(
    [property: System.Text.Json.Serialization.JsonRequired] bool PaceTick,
    [property: System.Text.Json.Serialization.JsonRequired] bool LowColor);
internal sealed record CompactBarSettings(int Version, string[] Leading, string[] Trailing, string[] Warnings,
    Dictionary<string, CompactQuotaSettings> Quotas, CompactSharedSettings? Shared, JsonElement Options, string? SingleTask,
    [property: JsonConverter(typeof(CompactBarSettings.IconChoiceConverter))] string? Icons = null)
{
    internal bool SeparateIcons => Icons == "separate";

    // Core treats even a non-string icons value as the default.
    private sealed class IconChoiceConverter : JsonConverter<string>
    {
        public override string? Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        {
            if (reader.TokenType == JsonTokenType.String) return reader.GetString();
            reader.Skip();
            return null;
        }
        public override void Write(Utf8JsonWriter writer, string value, JsonSerializerOptions options) => writer.WriteStringValue(value);
    }

    // Only projected, Core-normalized options are read by the renderer.
    internal CompactChoices Choices => Options.ValueKind == JsonValueKind.Object
        ? Options.Deserialize<CompactChoices>(PreferencesCodec.Json) ?? CompactChoices.Default : CompactChoices.Default;
    internal const int MaximumQuotas = 64;
    internal const int ByteLimit = 32768;
    internal static CompactBarSettings? Read(string? json)
    {
        if (json == null || System.Text.Encoding.UTF8.GetByteCount(json) > ByteLimit) return null;
        try
        {
            var settings = JsonSerializer.Deserialize<CompactBarSettings>(json, PreferencesCodec.Json);
            return settings is { Version: 1, Leading: not null, Trailing: not null, Warnings: not null, Quotas.Count: <= MaximumQuotas }
                && !settings.Leading.Any(id => id == null) && !settings.Trailing.Any(id => id == null) && !settings.Warnings.Any(id => id == null)
                && settings.Quotas.Values.All(q => q is { First.Provider: not null, First.Period: "5h" or "7d",
                    Show: "ringOnly" or "numberOnly" or "ringAndNumber", Number: "remaining" or "pace", NumberFrom: "first" or "second" or "alternate" }
                    && (q.Second == null || q.Second is { Provider: not null, Period: "5h" or "7d" }))
                && settings.Options.ValueKind is (JsonValueKind.Object or JsonValueKind.Null or JsonValueKind.Undefined)
                && settings.SingleTask is (null or "stage" or "count" or "percent") ? settings : null;
        }
        catch (JsonException) { return null; }
    }

    internal static bool HasLegacy(DesktopPreferences p) =>
        p.HasLegacyCompactSettings || p.CompactLayout != null || p.CompactComponentOptions != null ||
        p.CompactSingleTask != "stage" || p.CompactMetric != "remaining" || p.CodexQuotaWindow != "auto" ||
        p.ClaudeQuotaWindow != "auto" || p.ModuleWindows.Count != 0 || p.QuotaRingOuter != "" || p.QuotaRingInner != "" ||
        !p.WarningKinds.ToHashSet().SetEquals(DesktopPreferences.WarningChoices);

    internal static object Request(DesktopPreferences p, string language, string[] providers, JsonElement? context = null,
        bool attached = false, bool strip = false, object? action = null)
    {
        var input = new Dictionary<string, object?> { ["useQuotaComponents"] = true, ["language"] = language,
            ["providers"] = providers, ["attached"] = attached, ["strip"] = strip, ["size"] = p.CompactBarSize };
        if (action != null) input["action"] = JsonSerializer.SerializeToElement(action, PreferencesCodec.Json);
        if (context.HasValue) input["context"] = context;
        if (p.CompactBarConfiguration != null) input["configuration"] = p.CompactBarConfiguration;
        else if (HasLegacy(p))
        {
            input["layout"] = p.CompactLayout;
            input["componentOptions"] = p.CompactComponentOptions;
            input["warnings"] = p.WarningKinds;
            input["options"] = new { singleTask = p.CompactSingleTask, metric = p.CompactMetric, codexWindow = p.CodexQuotaWindow,
                claudeWindow = p.ClaudeQuotaWindow, moduleWindows = p.ModuleWindows, rings = new[] { p.QuotaRingOuter, p.QuotaRingInner } };
        }
        return input;
    }
}
