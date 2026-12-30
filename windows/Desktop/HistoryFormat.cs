using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;

namespace CodexPacer.Windows;

internal sealed record HistoryFormats(string Language, string Locale, string Decimal, string Group,
    IReadOnlyDictionary<string, string> Patterns)
{
    internal static HistoryFormats Default(string language)
    {
        bool zh = language.StartsWith("zh", StringComparison.OrdinalIgnoreCase);
        return new(language, zh ? "zh_CN" : "en_US", ".", ",", new Dictionary<string, string>
        {
            ["Md"] = "M/d", ["MMMd"] = zh ? "M月d日" : "MMM d",
            ["MMMdE"] = zh ? "M月d日EEE" : "EEE, MMM d", ["yMMMM"] = zh ? "y年M月" : "MMMM y",
            ["MMMM"] = "LLLL", ["MMM"] = "LLL", ["E"] = "ccc", ["y"] = zh ? "y年" : "y"
        });
    }
}

internal sealed class HistoryLabels(UiText catalog)
{
    private static readonly Regex Argument = new(@"%%|%(?:(\d+)\$)?(?:ld|d|@)", RegexOptions.CultureInvariant);
    internal UiText Catalog => catalog;
    internal string Text(string key, params object?[] args)
    {
        string platform = "windows.history." + key;
        return Fill(catalog.Text(catalog.Has(platform) ? platform : "history." + key), args);
    }

    internal static string Fill(string template, params object?[] args)
    {
        int next = 0;
        return Argument.Replace(template, match =>
        {
            if (match.Value == "%%") return "%";
            int index = match.Groups[1].Success ? int.Parse(match.Groups[1].Value, CultureInfo.InvariantCulture) - 1 : next++;
            return (uint)index < args.Length ? Convert.ToString(args[index], CultureInfo.InvariantCulture) ?? "" : match.Value;
        });
    }

    internal string ProviderNames(IEnumerable<HistoryImportProvider> providers)
    {
        var names = providers.Select(p => p.Name).ToArray();
        return names.Length switch
        {
            0 => "", 1 => names[0], 2 => Text("importTwo", names[0], names[1]),
            _ => Text("importThree", names[..^2].Aggregate((a, b) => Text("importMore", a, b)), names[^2], names[^1])
        };
    }
}

internal sealed class HistoryFormat
{
    private static readonly CultureInfo Invariant = CultureInfo.InvariantCulture;
    private readonly NumberFormatInfo numbers;
    private readonly IReadOnlyDictionary<string, string> patterns;
    internal CultureInfo Culture { get; }
    internal TimeZoneInfo Zone { get; }
    internal HistoryLabels Labels { get; }

    internal HistoryFormat(HistoryFormats formats, UiText text, TimeZoneInfo? zone = null)
    {
        Labels = new(text);
        Zone = zone ?? TimeZoneInfo.Local;
        Culture = CultureInfo.GetCultureInfo(formats.Language);
        patterns = formats.Patterns;
        numbers = new NumberFormatInfo { NumberDecimalSeparator = formats.Decimal, NumberGroupSeparator = formats.Group };
    }

    internal DateTime Date(long ms) => TimeZoneInfo.ConvertTime(DateTimeOffset.FromUnixTimeMilliseconds(ms), Zone).DateTime;
    internal long Midnight(long ms, int addDays = 0)
    {
        DateTime day = Date(ms).Date.AddDays(addDays);
        while (Zone.IsInvalidTime(day)) day = day.AddMinutes(1);
        var offset = Zone.IsAmbiguousTime(day) ? Zone.GetAmbiguousTimeOffsets(day).Max() : Zone.GetUtcOffset(day);
        return new DateTimeOffset(day, offset).ToUnixTimeMilliseconds();
    }

    internal string Time(long ms, bool seconds = false) => Date(ms).ToString(seconds ? "HH:mm:ss" : "HH:mm", Invariant);
    internal string Times(HistoryTaskRow row) => Time(row.Start) + "–" +
        (row.Result == "running" ? Labels.Text("liveNowMark").ToLower(Culture) : Time(row.Last));
    internal string Day(long ms) => Label(ms, "Md");
    internal string Ended(long ended, long now) => Midnight(ended) == Midnight(now) ? Time(ended)
        : Midnight(ended) == Midnight(now, -1) ? Labels.Text("yesterday") : Day(ended);
    internal string Label(long ms, string template) => Pattern(Date(ms), patterns[template]);
    internal string SlotLabel(int slot) => Pattern(new DateTime(2024, 1, 1).AddDays(slot / 24), patterns["E"]) +
        FormattableString.Invariant($" {slot % 24:00}:00–{(slot + 1) % 24:00}:00");

    internal string Pattern(DateTime date, string pattern)
    {
        var result = new StringBuilder();
        bool literal = false;
        for (int i = 0; i < pattern.Length;)
        {
            char c = pattern[i++];
            if (c == '\'')
            {
                if (i < pattern.Length && pattern[i] == '\'') { i++; result.Append(c); }
                else literal = !literal;
                continue;
            }
            if (literal || !"yMLdEc".Contains(c)) { result.Append(c); continue; }
            int first = i - 1;
            while (i < pattern.Length && pattern[i] == c) i++;
            int n = i - first;
            var names = Culture.DateTimeFormat;
            result.Append(c switch
            {
                'y' => n == 2 ? (date.Year % 100).ToString("00", Invariant) : date.Year.ToString(Invariant),
                'd' => date.Day.ToString(n == 2 ? "00" : "0", Invariant),
                'M' or 'L' when n <= 2 => date.Month.ToString(n == 2 ? "00" : "0", Invariant),
                'M' or 'L' => n == 3 ? names.GetAbbreviatedMonthName(date.Month) : names.GetMonthName(date.Month),
                _ => n < 4 ? names.GetAbbreviatedDayName(date.DayOfWeek) : names.GetDayName(date.DayOfWeek)
            });
        }
        return result.ToString();
    }

    // ICU rounds the shortest decimal representation. Binary fixed-point
    // formatting would turn e.g. 2.675 into 2.67 before rounding.
    private string Format(double value, int digits, bool fixedPlaces, bool groups = true)
    {
        if (!double.IsFinite(value)) return "—";
        string format = (groups ? "N" : "F") + digits;
        if (!decimal.TryParse(value.ToString("R", Invariant), NumberStyles.Float, Invariant, out decimal raw))
            return value.ToString(format, numbers);
        decimal rounded = decimal.Round(raw, digits, MidpointRounding.ToEven);
        string result = rounded.ToString(format, numbers);
        if (!fixedPlaces && digits > 0)
        {
            result = result.TrimEnd('0');
            if (result.EndsWith(numbers.NumberDecimalSeparator, StringComparison.Ordinal))
                result = result[..^numbers.NumberDecimalSeparator.Length];
        }
        return rounded == 0 && double.IsNegative(value) ? "-" + result : result;
    }

    internal string Number(double value, int precision = 0) => Format(value, precision, false);
    internal string Fixed(double value, int precision) => Format(value, precision, true);
    internal string Count(long value) => value.ToString("N0", numbers);
    internal string Tokens(double? value) => Compact(value, false);
    internal string TokensCell(double? value) => Compact(value, true);
    private string Compact(double? value, bool cell) => value switch
    {
        null => "—",
        >= 1e9 => Format(value.Value / 1e9, 2, cell) + "B",
        >= 1e6 => Format(value.Value / 1e6, 1, cell) + "M",
        >= 1e3 => Format(value.Value / 1e3, 1, cell) + "K",
        _ => Number(value.Value)
    };
    internal string Percent(double? value) => value switch
    {
        null => "—", > 0 and < 0.05 => "<" + Percent(0.1), _ => Number(value.Value, 1) + "%"
    };
    internal string WholePercent(double? value) => value is > 0 and < 0.5 ? "<" + Percent(1) :
        Percent(value is double percent ? Math.Round(percent, MidpointRounding.AwayFromZero) : null);
    internal string PercentCell(double? value) => value is 0 or >= 0.05 ? Fixed(value.Value, 1) + "%" : Percent(value);
    internal string Seconds(double? ms) => ms.HasValue ? Labels.Text("sec", Number(ms.Value / 1000, 2)) : "—";
    internal string SecondsCell(double? ms) => ms.HasValue ? Labels.Text("sec", Fixed(ms.Value / 1000, 1)) : "—";
    internal string ToolDuration(long ms) => ms < 60_000 ? Seconds(ms) : Duration(ms);
    internal string Duration(long ms)
    {
        if (ms < 60_000)
        {
            double unit = ms < 10_000 ? 100 : 1000;
            return Labels.Text("sec", Number(Math.Round(ms / unit, MidpointRounding.AwayFromZero) * unit / 1000, 1));
        }
        long hours = ms / 3_600_000, minutes = ms / 60_000 % 60;
        return string.Join(" ", new[] { hours > 0 ? Labels.Text("hr", Count(hours)) : null,
            minutes > 0 ? Labels.Text("min", Count(minutes)) : null }.Where(t => t != null));
    }
    internal static string Clock(long ms)
    {
        long seconds = Math.Max(0, ms / 1000), h = seconds / 3600, m = seconds / 60 % 60, s = seconds % 60;
        return h > 0 ? FormattableString.Invariant($"{h}:{m:00}:{s:00}") : FormattableString.Invariant($"{m}:{s:00}");
    }
    internal string Rate(double? value) => value.HasValue ? Number(value.Value) + " t/s" : "—";
    private string Currency(string sign, double amount, int digits) =>
        (double.IsNegative(amount) ? "-" : "") + sign + Fixed(Math.Abs(amount), digits);
    internal string Dollars(double? value) => value.HasValue ?
        Currency("$", value.Value, value >= 100 ? 0 : value >= 0.1 ? 2 : value > 0 ? 3 : 0) : "—";
    internal string WholeDollars(double value) => "$" + Format(value, 0, true, false);
    internal string Money(double value, string symbol = EngineWallet.DefaultSymbol) => Currency(symbol, value, 2);
    internal string Amount(HistoryUsage usage)
    {
        if (usage.Usd is double usd)
        {
            // Below ten cents a third decimal keeps the cost from reading as zero.
            if (usd is > 0 and < 0.001) return "<$0.001";
            return usd is > 0 and < 0.10 ? "$" + usd.ToString("F3", Invariant) : Money(usd, "$");
        }
        if (usage.Cny is double cost) return Money(cost);
        return usage.Credits is double credits ? Number(credits, 2) + " " + Labels.Text("credits") : Percent(usage.EstimatedPoints);
    }
    internal string? Delta(double? current, double? prior)
    {
        if (!current.HasValue || prior is not > 0) return null;
        double diff = current.Value / prior.GetValueOrDefault() - 1;
        return (diff > 0 ? "+" : "") + Percent(100 * diff);
    }
    internal string Metric(string metric, double? value) => metric switch
    {
        "tokens" => Tokens(value), "value" => Dollars(value), "time" => value is double ms ? Duration((long)ms) : "—",
        _ => Percent(value)
    };
    // Time ticks are hours. The corresponding raw metric uses milliseconds.
    internal string Tick(string metric, double value) => metric switch
    {
        "value" when value >= 10 || value == Math.Truncate(value) => WholeDollars(value),
        "time" => value < 1 ? Labels.Text("min", Number(value * 60)) : Labels.Text("hr", Number(value, 1)),
        _ => Metric(metric, value)
    };
}

internal static class HistoryScale
{
    private static readonly double[] Hours = [1.0 / 12, 1.0 / 6, .25, .5, 1, 2, 3, 4, 6, 8, 12, 24, 48, 72, 120, 168, 240];
    private static readonly int[] Steps = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 10800, 21600,
        43200, 86400, 172800, 604800];

    internal static double[] Ticks(double high, double low = 0, bool hours = false)
    {
        if (!double.IsFinite(high) || high <= 0) return [0, 1];
        double start = low > .4 * high ? low : 0;
        double unit = Math.Pow(10, Math.Floor(Math.Log10((high - start) / 4)));
        if (!double.IsFinite(unit) || unit <= 0) unit = high / 4;
        double[] steps = hours && high <= 960 ? Hours : [unit, 2 * unit, 2.5 * unit, 5 * unit, 10 * unit, 20 * unit];
        foreach (double step in steps)
        {
            double first = Math.Floor(start / step + 1e-9), last = Math.Max(first + 2, Math.Ceiling(high / step - 1e-9));
            if (last - first <= 4) return Enumerable.Range(0, (int)(last - first) + 1).Select(i => (first + i) * step).ToArray();
        }
        return [0, high / 2, high];
    }

    /// <summary>The decimals that tell an axis's amounts of money apart.</summary>
    internal static int Decimals(double[] ticks) =>
        ticks.All(t => Math.Abs(Math.Round(t * 100) - t * 100) < 1e-6) ? 2 : 3;

    internal static double Top(double maximum, double minimumStep = 1)
    {
        double half = Math.Max(minimumStep, maximum / 2), unit = Math.Pow(10, Math.Floor(Math.Log10(half)));
        double step = Math.Ceiling(half / unit) * unit;
        if (unit > 1)
            foreach (double factor in new[] { 1.2, 1.5, 2.5 })
                if (factor * unit >= half) step = Math.Min(step, factor * unit);
        return 2 * step;
    }

    internal sealed record TimeMarks(long[] Marks, long Step, HistoryFormat Format)
    {
        internal string Label(long at) => Format.Midnight(at) == at ? Format.Day(at) : Format.Time(at, Step < 60_000);
    }

    internal static TimeMarks Times(long start, long end, int limit, HistoryFormat format)
    {
        long step = Steps.FirstOrDefault(s => (end - start) / (s * 1000L) < limit, Steps[^1]) * 1000L;
        if (end <= start || limit <= 0) return new([], step, format);
        List<long> marks = [];
        long day = format.Midnight(start);
        int stride = (int)Math.Max(1, step / 86_400_000);
        while (day <= end && marks.Count <= limit)
        {
            long next = format.Midnight(day, stride);
            if (step >= 86_400_000)
            {
                if (day >= start) marks.Add(day);
            }
            else
            {
                long first = day + (Math.Max(0, start - day) + step - 1) / step * step;
                for (long mark = first; mark <= end && mark < next && marks.Count <= limit; mark += step) marks.Add(mark);
            }
            day = next;
        }
        return new(marks.ToArray(), step, format);
    }
}

internal sealed class HistoryStatsAxis
{
    internal string[] Labels { get; }
    internal string[] Titles { get; }
    internal HashSet<int> Labeled { get; }
    internal int? Current { get; }
    internal HistoryStatsAxis(HistoryOverview overview, HistoryFormat format)
    {
        var bins = overview.Bins;
        int today = Array.FindIndex(bins, b => b.Start <= overview.Through && overview.Through < b.End);
        if (today >= 0 && overview.Next == null) Current = today;
        Labels = bins.Select((b, i) => i == Current && overview.Period != "year" ? format.Labels.Text("today") : b.Label).ToArray();
        Titles = bins.Select(b => format.Label(b.Start, overview.Period == "year" ? "yMMMM" : "MMMdE")).ToArray();
        Labeled = Enumerable.Range(0, bins.Length).Where(i => i % Math.Max(1, bins.Length / 9) == 0).ToHashSet();
        if (Current is int now && Labeled.Add(now)) { Labeled.Remove(now - 1); Labeled.Remove(now + 1); }
    }
    internal static HistoryTaskRange Range(HistoryOverview overview, int bin)
    {
        if ((uint)bin >= overview.Bins.Length) return HistoryTaskRange.Span(overview.Start, overview.End);
        var b = overview.Bins[bin];
        return overview.Period == "year" ? HistoryTaskRange.Span(b.Start, b.End) : HistoryTaskRange.Day(b.Start);
    }
}
