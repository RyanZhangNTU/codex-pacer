using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Media;

namespace CodexPacer.Windows;

internal delegate SolidColorBrush HistoryInk(HistoryPalette palette);

internal sealed class HistoryPalette
{
    internal bool Dark { get; }
    internal bool HighContrast { get; }
    internal string Accent { get; }
    internal SolidColorBrush Card { get; }
    internal SolidColorBrush Primary { get; }
    internal SolidColorBrush Secondary { get; }
    internal SolidColorBrush Highlight { get; }
    internal SolidColorBrush Warning { get; }
    internal SolidColorBrush Fill { get; }
    internal SolidColorBrush Grid { get; }
    internal SolidColorBrush Reference { get; }
    internal SolidColorBrush Read { get; }
    internal SolidColorBrush Write { get; }
    internal SolidColorBrush Input { get; }
    internal SolidColorBrush Output { get; }
    internal SolidColorBrush Tool { get; }
    internal SolidColorBrush Background { get; }
    internal SolidColorBrush Other { get; }
    internal SolidColorBrush Amount => Read;
    internal SolidColorBrush[] Groups { get; }
    internal SolidColorBrush[] Warm { get; }
    internal SolidColorBrush[] Cool { get; }
    private readonly Dictionary<string, SolidColorBrush> providers = new(StringComparer.Ordinal);

    internal HistoryPalette(FrameworkElement owner, string? accent = null)
    {
        SolidColorBrush Resource(string key, int fallback) => owner.TryFindResource(key) is SolidColorBrush brush
            ? (SolidColorBrush)brush.GetAsFrozen() : Rgb(fallback);
        Primary = Resource("SettingsPrimary", 0x242424);
        Secondary = Resource("SettingsSecondary", 0x6C6C6C);
        Card = Resource("SettingsCard", 0xFFFFFF);
        Dark = Card.Color.R + Card.Color.G + Card.Color.B < 384;
        HighContrast = Primary.Color == Secondary.Color;
        Accent = accent ?? PacerPalette.Accent;
        Highlight = Resource("SettingsAccent", 0x007AFF);
        Warning = Resource("SettingsWarning", 0xC25F00);
        Fill = Resource("SettingsFill", 0xEEEEEE);
        Grid = Fade(Resource("SettingsSeparator", 0xE6E6E6), HighContrast ? 1 : .8);
        Reference = Fade(Secondary, HighContrast ? 1 : .55);
        SolidColorBrush Pair(int dark, int light, bool alternate = false) => HighContrast
            ? alternate ? Highlight : Primary : Rgb(Dark ? dark : light);
        Read = Pair(0x37A3D0, 0x1F8DB8);
        Write = Pair(0xD58820, 0xCC7A0A, true);
        Input = Pair(0x8059DC, 0x7450D8);
        Output = Pair(0xE0608E, 0xC93F78, true);
        Groups = [Read, Write, Input, Output, Pair(0x86D98E, 0x3E6B1E)];
        Tool = Pair(0x6C6E77, 0xB4B7BF);
        Background = Pair(0x50525A, 0xCFD1D7, true);
        Other = Fade(Secondary, HighContrast ? 1 : .4);
        Warm = [Pair(0xB95689, 0xD4609D), Pair(0xF3DA7A, 0x880947), Pair(0x827525, 0x7A4306)];
        Cool = [Pair(0xB3A9F0, 0x2F58C8), Pair(0x2098DB, 0x4F91E2), Pair(0x765FCA, 0x393A76)];
    }

    internal SolidColorBrush Service(string provider)
    {
        if (HighContrast) return Primary;
        if (!providers.TryGetValue(provider, out var ink))
            providers[provider] = ink = (SolidColorBrush)PacerPalette.ProviderShade(provider, !Dark, Accent);
        return ink;
    }

    /// <summary>A service's quota. Its second one has a color of its own.</summary>
    internal SolidColorBrush Quota(string provider, int place)
    {
        if (place <= 0) return Service(provider);
        if (HighContrast) return Highlight;
        return Accent == "multicolor" ? Cool[1] : Deeper(Service(provider), place);
    }

    internal static HistoryInk Quota(HistoryNames names, HistoryMeter meter)
    {
        int place = names.GroupPlace(meter);
        return p => p.Quota(meter.Provider, place);
    }

    /// <summary>Beside the color of a service that offers several vendors' models.</summary>
    internal SolidColorBrush[] Mixed => [Write, Groups[4], Output, Cool[1]];

    internal static HistoryInk Group(HistoryGroup group, int index, HistoryModelColors models) => group.Kind switch
    {
        "service" when group.Provider is string provider => p => p.Service(provider),
        "model" when group.Provider != null => models.Color(group.Provider, group.Model ?? ""),
        "read" => p => p.Read, "write" => p => p.Write, "input" => p => p.Input, "output" => p => p.Output,
        "project" or "local" or "collaboration" or "machine" or "main" or "subagent" => p => p.Groups[index % p.Groups.Length],
        _ => p => p.Other
    };

    internal static SolidColorBrush Rgb(int rgb) => PacerPalette.Ink((byte)(rgb >> 16), (byte)(rgb >> 8), (byte)rgb);
    internal static SolidColorBrush Fade(SolidColorBrush color, double opacity)
    {
        if (opacity == 1) return color;
        var brush = color.Clone();
        brush.Opacity *= Math.Clamp(opacity, 0, 1);
        brush.Freeze();
        return brush;
    }

    internal static SolidColorBrush Deeper(SolidColorBrush ink, int step)
    {
        if (step <= 0) return ink;
        var c = ink.Color;
        double max = Math.Max(c.R, Math.Max(c.G, c.B)), min = Math.Min(c.R, Math.Min(c.G, c.B));
        double brightness = max * (step == 1 ? .78 : .6);
        double saturation = max == 0 ? 0 : Math.Min(1, (1 - min / max) * (step == 1 ? 1.25 : 1.35));
        byte Channel(byte v) => (byte)Math.Round(brightness * (1 - saturation * (max - v) / Math.Max(1, max - min)));
        return PacerPalette.Ink(Channel(c.R), Channel(c.G), Channel(c.B));
    }
}

internal sealed class HistoryModelColors
{
    private readonly Dictionary<HistoryModelChoice, int> steps = [];
    private readonly HashSet<string> mixed;

    /// <summary>A model's family picks its hue and older versions take deeper
    /// shades. In a service with several vendors' models, each takes the next hue
    /// when it is first used. <paramref name="order"/> lists them by that day.</summary>
    internal HistoryModelColors(IEnumerable<HistoryModelChoice>? order = null, IEnumerable<string>? mixedVendors = null)
    {
        mixed = new(mixedVendors ?? [], StringComparer.Ordinal);
        var choices = (order ?? []).ToArray();
        Dictionary<string, int> places = new(StringComparer.Ordinal);
        foreach (var choice in choices.Where(c => mixed.Contains(c.Provider)))
        {
            int place = places.GetValueOrDefault(choice.Provider);
            if (steps.TryAdd(choice, place)) places[choice.Provider] = place + 1;
        }
        Dictionary<(string, int), int> seen = [];
        foreach (var choice in choices.Where(c => !mixed.Contains(c.Provider)).Reverse())
        {
            var key = (choice.Provider, Family(choice));
            int age = seen.GetValueOrDefault(key);
            if (steps.TryAdd(choice, age)) seen[key] = age + 1;
        }
    }
    internal HistoryInk Color(string provider, string model)
    {
        var choice = new HistoryModelChoice(provider, model);
        if (mixed.Contains(provider))
        {
            int place = steps.GetValueOrDefault(choice);
            return p =>
            {
                if (p.HighContrast) return place % 2 == 0 ? p.Primary : p.Highlight;
                var own = p.Service(provider);
                if (p.Accent != "multicolor") return HistoryPalette.Fade(own, (place % 4) switch { 0 => 1, 1 => .62, 2 => .4, _ => .26 });
                SolidColorBrush[] hues = [own, .. p.Mixed];
                return HistoryPalette.Deeper(hues[place % hues.Length], Math.Min(place / hues.Length, 2));
            };
        }
        int family = Family(choice), age = Math.Min(2, steps.GetValueOrDefault(choice));
        return p =>
        {
            if (p.HighContrast) return family % 2 == 0 ? p.Primary : p.Highlight;
            if (family == 0) return HistoryPalette.Deeper(p.Service(provider), age);
            if (p.Accent != "multicolor")
                return HistoryPalette.Fade(p.Service(provider), family switch { 1 => .62, 2 => .4, _ => .26 });
            return HistoryPalette.Deeper((provider == "claude" ? p.Warm : p.Cool)[family - 1], age);
        };
    }
    private static int Family(HistoryModelChoice choice)
    {
        string id = choice.Model.ToLowerInvariant();
        return choice.Provider switch
        {
            "claude" => id.Contains("opus") ? 0 : id.Contains("sonnet") ? 1 : id.Contains("haiku") ? 2 : 3,
            "codex" => id.Contains("astra") ? 0 : id.Contains("sol") ? 1 : id.Contains("luna") ? 2 : 3,
            _ => 0
        };
    }
}

// SettingsPalette replaces these resources when the window changes appearance.
internal abstract class HistorySurface : FrameworkElement
{
    private HistoryPalette? palette;
    protected HistoryPalette Palette => palette ??= new HistoryPalette(this);
    private static DependencyProperty Watch(string name) => DependencyProperty.Register(name, typeof(Brush),
        typeof(HistorySurface), new FrameworkPropertyMetadata(null, FrameworkPropertyMetadataOptions.AffectsRender,
            (owner, _) => ((HistorySurface)owner).palette = null));
    private static readonly DependencyProperty CardProperty = Watch("CardInk");
    private static readonly DependencyProperty AccentProperty = Watch("AccentInk");
    private static readonly DependencyProperty PrimaryProperty = Watch("PrimaryInk");

    protected HistorySurface()
    {
        UseLayoutRounding = true;
        SnapsToDevicePixels = true;
        SetResourceReference(CardProperty, "SettingsCard");
        SetResourceReference(AccentProperty, "SettingsAccent");
        SetResourceReference(PrimaryProperty, "SettingsPrimary");
    }
}
