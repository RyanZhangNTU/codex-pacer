using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text.Json;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using static CodexPacer.Windows.HistoryControls;

namespace CodexPacer.Windows;

internal enum HistoryColumn { Turn, Time, Tokens, Value, Quota, Speed, Ended }

internal sealed class HistoryTaskTable(HistoryFormat format)
{
    internal const double Icon = 30, Inset = 16, Gap = 12, Button = 32, Dot = 8, DotGap = 10, FontSize = 12;
    private const double Narrow = 660;
    private HistoryLabels Labels => format.Labels;
    internal static HistoryColumn[] Running(double width) => [HistoryColumn.Turn, .. Used(width), HistoryColumn.Speed];
    internal static HistoryColumn[] Endings(double width) => [HistoryColumn.Time, .. Used(width), HistoryColumn.Ended];
    internal static HistoryColumn[] All(double width, HistoryColumn? sorted = null) =>
        sorted == HistoryColumn.Tokens && width < Narrow
            ? [HistoryColumn.Time, HistoryColumn.Tokens, HistoryColumn.Value, HistoryColumn.Quota]
            : [HistoryColumn.Time, .. Used(width), HistoryColumn.Speed];
    private static HistoryColumn[] Used(double width) => width < Narrow
        ? [HistoryColumn.Value, HistoryColumn.Quota] : [HistoryColumn.Tokens, HistoryColumn.Value, HistoryColumn.Quota];
    internal static HistoryColumn? Sorted(string sort) => sort switch
    {
        "tokens" => HistoryColumn.Tokens, "value" => HistoryColumn.Value,
        "duration" => HistoryColumn.Time, "slowest" => HistoryColumn.Speed, _ => null
    };
    internal static double Width(HistoryColumn column) => column switch
    {
        HistoryColumn.Turn => 60, HistoryColumn.Time => 74, HistoryColumn.Tokens => 52,
        HistoryColumn.Value => 56, HistoryColumn.Quota => 68, _ => 58
    };

    internal string Name(HistoryColumn column) => column switch
    {
        HistoryColumn.Turn => Labels.Catalog.Text("overview.turn"), HistoryColumn.Time => Labels.Catalog.Text("overview.took"),
        HistoryColumn.Quota => Labels.Catalog.Text("overview.quota_used"), HistoryColumn.Ended => Labels.Catalog.Text("overview.ended_at"),
        HistoryColumn.Tokens => Labels.Text("tokens"), HistoryColumn.Value => Labels.Text("value"), _ => Labels.Text("speed")
    };
    internal string Cell(HistoryColumn column, HistoryUsage? usage) => usage == null ? "" : column switch
    {
        HistoryColumn.Time => usage.RunningMS > 0 ? format.Duration(usage.RunningMS) : "—",
        HistoryColumn.Tokens => format.TokensCell(usage.Tokens.Total),
        HistoryColumn.Value => format.Dollars(usage.ApiDollars),
        HistoryColumn.Quota => usage.Cost == null && usage.Credits == null ? format.PercentCell(usage.EstimatedPoints) : format.Amount(usage),
        _ => ""
    };
    internal FrameworkElement ColumnNames(HistoryColumn[] columns, HistoryColumn? sorted = null, double end = Button)
    {
        var header = Cells(columns, Name, sorted, secondary: true, header: true);
        header.Margin = new(0, 0, Inset + end - 4, 0);
        return header;
    }
    internal FrameworkElement Cells(HistoryColumn[] columns, Func<HistoryColumn, string> value, HistoryColumn? sorted = null,
        bool secondary = false, bool header = false)
    {
        var cells = new StackPanel { Orientation = Orientation.Horizontal, UseLayoutRounding = true, HorizontalAlignment = HorizontalAlignment.Right };
        foreach (var column in columns)
        {
            string text = value(column);
            var cell = Text(text, FontSize, secondary && column != sorted);
            cell.TextAlignment = TextAlignment.Right;
            cell.Width = Width(column);
            if (cells.Children.Count > 0) cell.Margin = new(10, 0, 0, 0);
            AutomationProperties.SetName(cell, header || text.Length == 0 ? text : Name(column) + " " + text);
            cells.Children.Add(cell);
        }
        return cells;
    }

    internal static FrameworkElement Places(IEnumerable<HistoryPlace> places, string title)
    {
        var visible = places.Where(p => p.Name != title).ToArray();
        var children = visible.Select(p =>
        {
            int[] starts = StringInfo.ParseCombiningCharacters(p.Name);
            string shown = starts.Length <= 32 ? p.Name : p.Name[..starts[16]] + "…" + p.Name[starts[^15]..];
            var label = Note(shown);
            AutomationProperties.SetName(label, p.Name);
            FrameworkElement? symbol = p.Kind switch
            {
                "server" => Glyph("server.rack", 12), "cloud" => Glyph("cloud", 12),
                "collaboration" => Glyph("person.2", 12), "project" => FolderGlyph(), _ => null
            };
            return symbol == null ? (FrameworkElement)label : Row(4, 1, symbol, label);
        }).ToArray();
        int project = Array.FindIndex(visible, p => p.Kind == "project");
        var row = Row(10, project >= 0 ? project : children.Length - 1, children);
        row.ClipToBounds = true;
        AutomationProperties.SetName(row, string.Join(", ", visible.Select(p => p.Name)));
        return row;
    }

    private static FrameworkElement FolderGlyph()
    {
        var path = new System.Windows.Shapes.Path { Width = 11, Height = 10, Stretch = Stretch.Uniform, StrokeThickness = 1,
            Data = Geometry.Parse("M1,2 L5,2 7,4 14,4 14,12 1,12 Z M1,6 H14"), VerticalAlignment = VerticalAlignment.Center };
        path.SetResourceReference(System.Windows.Shapes.Shape.StrokeProperty, "SettingsSecondary");
        return path;
    }
    internal FrameworkElement Model(string name, string? effort, string provider, HistorySpeed mode, double size = 11.5, bool spoken = false)
    {
        var model = new HistoryModelText("", provider, size);
        SpeedMark.SetModel(model, name, mode, Labels.Catalog, spoken);
        if (effort == null) return model;
        var detail = new HistoryModelText(effort, provider, size) { Opacity = .62 };
        return Row(4, 0, model, detail);
    }

    internal FrameworkElement AgentCount(int count)
    {
        var number = Text(format.Count(count), 11, true);
        AutomationProperties.SetName(number, Labels.Text(count == 1 ? "subagentTotalOne" : "subagentTotal", number.Text));
        return Row(2, -1, Glyph("person.2", 12), number);
    }

    internal static EngineTaskRow GlyphRow(HistoryIcon icon, string id, bool unread = true)
    {
        JsonElement? Field(string key) => icon.Progress is { ValueKind: JsonValueKind.Object } p && p.TryGetProperty(key, out var v) ? v : null;
        string? Word(string key) => Field(key) is { ValueKind: JsonValueKind.String } v ? v.GetString() : null;
        var fraction = icon.Progress is { ValueKind: JsonValueKind.Number } ? icon.Progress : Field("fraction");
        var context = icon.ContextLevel;
        EngineContextLevel? level = context != null
            ? new(context.UsedTokens, context.CapacityTokens, context.Fraction, context.MeasuredAt / 1000.0)
            : icon.Context is double fill ? new(0, 0, fill, 0) : null;
        return new(icon.Id ?? id, icon.Provider, "", "", null, null, null, "", icon.Symbol, icon.Attention,
            "", null, null, false, null, null, 0, unread, icon.Symbol == "xmark.circle", icon.Dimmed || !unread, null, false,
            ProgressState: icon.ProgressState ?? Word("state"), ProgressMode: icon.ProgressMode ?? Word("mode"),
            ProgressFraction: icon.ProgressFraction ?? (fraction is { ValueKind: JsonValueKind.Number } n ? n.GetDouble() : (double?)null),
            ProgressStale: icon.ProgressStale ?? (Field("stale") is { ValueKind: JsonValueKind.True or JsonValueKind.False } b ? b.GetBoolean() : (bool?)null),
            ProgressText: icon.ProgressText, ContextLevel: level, CompactingSince: icon.CompactingSince / 1000.0);
    }

    private sealed class HistoryModelText : TextBlock
    {
        private readonly string provider;
        private static DependencyProperty Watch(string name) => DependencyProperty.Register(name, typeof(Brush), typeof(HistoryModelText),
            new PropertyMetadata(null, (owner, _) => ((HistoryModelText)owner).Refresh()));
        private static readonly DependencyProperty CardInk = Watch("CardInk");
        private static readonly DependencyProperty AccentInk = Watch("AccentInk");
        internal HistoryModelText(string name, string provider, double size)
        {
            this.provider = provider;
            Text = name; FontSize = size; FontWeight = FontWeights.Medium; FontFamily = PacerFonts.Interface;
            TextTrimming = TextTrimming.CharacterEllipsis; VerticalAlignment = VerticalAlignment.Center;
            SetResourceReference(CardInk, "SettingsCard");
            SetResourceReference(AccentInk, "SettingsAccent");
        }
        private void Refresh() => Foreground = new HistoryPalette(this).Service(provider);
    }

    internal string Heading(long day, long now)
    {
        if (format.Midnight(day) == format.Midnight(now)) return Labels.Catalog.Text("deepseek.group.today");
        if (format.Midnight(day) == format.Midnight(now, -1)) return Labels.Text("yesterday");
        string date = format.Label(day, "MMMdE"), year = format.Label(day, "y");
        return Labels.Catalog.Language == "zh-Hans" ? year + date : date + ", " + year;
    }
}

internal sealed class HistoryChoices
{
    private readonly HashSet<string> repeated;
    private readonly Dictionary<string, string> machines = [];
    internal (HistoryTaskSource? Id, string Title)[] Sources { get; }

    internal HistoryChoices(HistoryFormat format, HistoryNames names, IEnumerable<HistoryFolder> folders)
    {
        repeated = folders.GroupBy(f => f.Name).Where(g => g.Count() > 1).Select(g => g.Key).ToHashSet();
        List<(HistoryTaskSource? Id, string Title)> options =
        [
            (null, format.Labels.Text("all")), (new("local"), format.Labels.Text("onDevice")),
            (new("collaboration"), format.Labels.Text("viaClaude"))
        ];
        foreach (var group in names.Machines.GroupBy(m => m.Value.Transport == "wsl" && m.Value.Name != "WSL"
                     ? "WSL · " + m.Value.Name : m.Value.Name))
        {
            bool ambiguous = group.Count() > 1 || options.Any(o => o.Title == group.Key);
            int length = 4;
            string Prefix(string host) => host[..Math.Min(host.Length, length)];
            while (group.Select(m => Prefix(m.Key)).Distinct().Count() < group.Count()) length++;
            foreach (var entry in group) machines[entry.Key] = ambiguous ? group.Key + " · " + Prefix(entry.Key) : group.Key;
        }
        foreach (var pair in machines.OrderBy(p => p.Value, StringComparer.Create(format.Culture, false)))
            options.Add((new("machine", pair.Key), pair.Value));
        Sources = options.ToArray();
    }
    internal string? Source(HistoryTaskSource? source) => source == null ? null : Sources.FirstOrDefault(s => s.Id == source).Title;
    internal string Project(string name, string? host) => host != null && repeated.Contains(name) && machines.TryGetValue(host, out string? machine)
        ? name + " · " + machine : name;
}

internal sealed class HistoryAgentNames(HistoryFormat format, HistoryAgent[] agents, IReadOnlyDictionary<string, HistoryAgentName> names)
{
    internal string Title(HistoryAgent agent)
    {
        if (agent.Main) return format.Labels.Text("mainAgent");
        int index = Array.FindIndex(agents.Where(a => !a.Main).ToArray(), a => a.Id == agent.Id);
        return names.GetValueOrDefault(agent.Id)?.Title ?? format.Labels.Text("agentFallback", format.Count(Math.Max(0, index) + 1));
    }
    internal string? Tag(HistoryAgent agent) => agent.Main ? null : names.GetValueOrDefault(agent.Id)?.Type;
    internal string When(HistoryAgent agent) => format.Time(agent.Start) + (agent.Last - agent.Start < 120_000
        ? " · " + format.Duration(agent.Last - agent.Start) : "–" + format.Time(agent.Last));
}
