using System;
using System.Collections.Generic;
using System.Linq;

namespace CodexPacer.Windows;

internal sealed class HistorySpeedScale
{
    internal double[] Ticks { get; }
    internal double Top => Ticks.Length == 0 ? 0 : Ticks[^1];
    internal HistorySpeedScale(HistoryTimelineSample[] samples)
    {
        double[] rates = samples.Select(s => s.Rate).OfType<double>().Order().ToArray();
        if (rates.Length == 0) { Ticks = []; return; }
        double peak = rates[rates.Length - 1 - rates.Length / 20];
        for (int i = 1; i < samples.Length; i++)
            if (samples[i].Follows(samples[i - 1]) && samples[i - 1].Trend is double a && samples[i].Trend is double b)
                peak = Math.Max(peak, Math.Max(a, b));
        Ticks = HistoryScale.Ticks(Math.BitIncrement(Math.Min(rates[^1], peak * 1.25)));
    }
    internal double Share(double rate) => Top > 0 ? Math.Min(1, rate / Top) : 0;
    internal bool Clips(double rate) => rate > Top;
}

internal enum HistoryTrack { User, Model, Tools, Background, Agents, Speed, Context, Output }
internal sealed record HistoryTrackBand(HistoryTrack Row, double Top, double Height)
{
    internal double Bottom => Top + Height;
}

internal sealed class HistoryAgentStack
{
    internal const int Limit = 8;
    internal Dictionary<string, int> Slots { get; } = [];
    internal int Rows { get; }
    internal double Bar => Rows <= 2 ? 6 : Rows <= 4 ? 4 : 2;
    internal double Height => Math.Max(16, Rows * (Bar + 1) + 5);
    internal HistoryAgentStack(IEnumerable<HistoryAgent> agents)
    {
        List<long> ends = [];
        foreach (var agent in agents)
        {
            if (agent.Main) continue;
            int row = ends.FindIndex(end => end <= agent.Start);
            if (row < 0) row = Math.Min(ends.Count, Limit - 1);
            if (row == ends.Count) ends.Add(agent.Last);
            else ends[row] = Math.Max(ends[row], agent.Last);
            Slots[agent.Id] = row;
        }
        Rows = Math.Max(1, ends.Count);
    }
    internal double Y(int slot) => (Height - Rows * (Bar + 1) + 1) / 2 + slot * (Bar + 1);
    internal int Slot(double y) => Math.Clamp((int)((y - Y(0)) / (Bar + 1)), 0, Rows - 1);
}

internal static class HistoryTrackLayout
{
    internal static long Window(long turn, long now) => (now - turn) switch
    {
        <= 180_000 => 180_000, <= 300_000 => 300_000, <= 600_000 => 600_000, _ => 900_000
    };
    internal static HistoryTrack[] Rows(HistoryLane[] lanes, HistoryTimelineSample[] samples, bool agents, bool focused, bool live = false)
    {
        List<HistoryTrack> rows = [];
        if (!live && (focused || lanes.Any(l => l.Kind == "user"))) rows.Add(HistoryTrack.User);
        rows.Add(HistoryTrack.Model);
        if (live || lanes.Any(l => l.Kind == "tool")) rows.Add(HistoryTrack.Tools);
        if (lanes.Any(l => l.Kind == "background")) rows.Add(HistoryTrack.Background);
        if (agents) rows.Add(HistoryTrack.Agents);
        if (live ? samples.Length > 0 : samples.Any(r => r.Rate != null)) rows.Add(HistoryTrack.Speed);
        if (live ? samples.Length > 0 : samples.Any(r => r.ContextPercent != null)) rows.Add(HistoryTrack.Context);
        if (!live && samples.Any(r => r.Output > 0)) rows.Add(HistoryTrack.Output);
        return rows.ToArray();
    }
    internal static bool Lane(HistoryTrack row) => row is not (HistoryTrack.Speed or HistoryTrack.Context or HistoryTrack.Output);
    internal static HistoryTrackBand[] Bands(HistoryTrack[] rows, double agents, bool live = false)
    {
        List<HistoryTrackBand> bands = [];
        double y = 0;
        foreach (var row in rows)
        {
            if (bands.Count > 0) y += Lane(row) && Lane(bands[^1].Row) ? 5 : 16;
            double height = row switch
            {
                HistoryTrack.Speed => live ? 60 : 64, HistoryTrack.Context => live ? 48 : 72,
                HistoryTrack.Output => 38, HistoryTrack.Background => 16, HistoryTrack.Agents => agents, _ => 22
            };
            bands.Add(new(row, y, height));
            y += height;
        }
        return bands.ToArray();
    }
    internal static int? Nearest(HistoryTimelineSample[] samples, long at)
    {
        int? best = null;
        long distance = long.MaxValue, middle = long.MaxValue;
        for (int i = 0; i < samples.Length; i++)
        {
            var s = samples[i];
            long d = Math.Max(0, Math.Max(s.Start - at, at - s.End)), m = Math.Abs(s.Midpoint - at);
            if (d < distance || d == distance && m < middle) { best = i; distance = d; middle = m; }
        }
        return best;
    }

    internal static long ContextEnd(HistoryTimelineSample sample, HistoryTimelineSample? next, long end, bool live)
    {
        long until = next == null ? live ? end : sample.End :
            next.Segment == sample.Segment || next.Start - sample.End < 120_000 ? next.Start : sample.End;
        return Math.Min(sample.CompactionAt ?? until, until);
    }

    // Retain the strongest reading in each device pixel. A selected request
    // always wins its pixel and remains addressable in the unmerged array.
    internal static int[] Merge<T>(T[] values, Func<T, int> pixel, Func<T, double> weight, int? selected = null)
    {
        List<int> result = [];
        Dictionary<int, int> positions = [];
        for (int i = 0; i < values.Length; i++)
        {
            int x = pixel(values[i]);
            if (!positions.TryGetValue(x, out int pos))
            {
                positions[x] = result.Count;
                result.Add(i);
            }
            else if (i == selected || result[pos] != selected && weight(values[i]) > weight(values[result[pos]]))
                result[pos] = i;
        }
        return result.ToArray();
    }
}
