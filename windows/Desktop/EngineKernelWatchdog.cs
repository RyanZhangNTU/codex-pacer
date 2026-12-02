using System;
using System.IO;
using System.Linq;
using System.Text.Json;

namespace CodexPacer.Windows;

internal readonly record struct KernelReading(TimeSpan Duration, double Fraction);

internal sealed class EngineKernelWindow
{
    internal static readonly TimeSpan Interval = TimeSpan.FromSeconds(1);
    internal static readonly TimeSpan Window = TimeSpan.FromSeconds(2);
    internal const double Threshold = 0.40;
    private TimeSpan? previous;
    private TimeSpan previousKernel, elapsed, consumed;

    internal void Reset()
    {
        previous = null;
        elapsed = consumed = TimeSpan.Zero;
    }

    internal KernelReading? Observe(TimeSpan now, TimeSpan? kernel)
    {
        if (kernel == null) { Reset(); return null; }
        var span = now - previous;
        var delta = kernel.Value - previousKernel;
        previous = now;
        previousKernel = kernel.Value;
        // A late UI tick can straddle sleep, a debugger stop or a busy dispatcher.
        if (span == null || span <= TimeSpan.Zero || span > Interval * 1.5 ||
            delta.TotalSeconds < Threshold * span.Value.TotalSeconds)
        {
            elapsed = consumed = TimeSpan.Zero;
            return null;
        }
        elapsed += span.Value;
        consumed += delta;
        return elapsed >= Window ? new(elapsed, consumed / elapsed) : null;
    }
}

internal sealed class EngineKernelWatchdog(string budgetPath, EngineCrashLog log, Action restart)
{
    internal const int Budget = 2;
    internal const long HourMilliseconds = 3_600_000;
    private readonly EngineKernelWindow window = new();
    private long retryAt;
    internal bool RestartRequested { get; private set; }

    internal void Reset() => window.Reset();

    internal void RestartFailed()
    {
        RestartRequested = false;
        Reset();
    }

    internal void Sample(TimeSpan now, TimeSpan? kernel, long uptimeMs)
    {
        if (RestartRequested || uptimeMs < retryAt) return;
        if (window.Observe(now, kernel) is not { } reading) return;
        Reset();
        var (count, delay) = Reserve(uptimeMs);
        log.RecordWatchdog(reading.Duration, reading.Fraction, count, delay == 0);
        if (delay != 0) { retryAt = uptimeMs + delay; return; }
        RestartRequested = true;
        restart();
    }

    // System uptime spans app launches and is independent of wall-clock edits.
    // After a reboot, charging an old entry against the new boot can only
    // extend the hold. Only two millisecond counters are kept.
    private (int Count, long Delay) Reserve(long uptimeMs)
    {
        try
        {
            using var lease = new FileStream(budgetPath + ".lock", FileMode.OpenOrCreate, FileAccess.Write, FileShare.None);
            long[] history;
            try
            {
                using var file = File.OpenRead(budgetPath);
                if (file.Length > 128) throw new InvalidDataException();
                history = JsonSerializer.Deserialize<long[]>(file) ?? throw new InvalidDataException();
                if (history.Length > Budget || history.Any(t => t < 0)) throw new InvalidDataException();
            }
            catch (FileNotFoundException) { history = []; }
            var recent = history.Select(t => t > uptimeMs ? 0 : t)
                .Where(t => uptimeMs - t < HourMilliseconds).Order().ToList();
            bool allowed = recent.Count < Budget;
            if (allowed) recent.Add(uptimeMs);
            using (var pending = File.Create(budgetPath + ".tmp"))
            {
                JsonSerializer.Serialize(pending, recent);
                pending.Flush(flushToDisk: true);
            }
            File.Move(budgetPath + ".tmp", budgetPath, overwrite: true);
            return (recent.Count, allowed ? 0 : HourMilliseconds - (uptimeMs - recent[0]));
        }
        catch (Exception e) when (e is IOException or InvalidDataException or UnauthorizedAccessException or JsonException)
        { return (-1, HourMilliseconds); }
    }
}
