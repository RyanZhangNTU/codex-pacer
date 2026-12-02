using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;

namespace CodexPacer.Windows;

internal readonly record struct KernelReading(TimeSpan Duration, double Fraction);

internal sealed class EngineKernelWindow
{
    internal static readonly TimeSpan Interval = TimeSpan.FromSeconds(1);
    internal static readonly TimeSpan Window = TimeSpan.FromSeconds(10);
    internal const double Threshold = 0.20;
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
            delta / span.Value < Threshold)
        {
            elapsed = consumed = TimeSpan.Zero;
            return null;
        }
        elapsed += span.Value;
        consumed += delta;
        return elapsed >= Window ? new(elapsed, consumed / elapsed) : null;
    }
}

internal sealed class EngineKernelWatchdog(string threadName, string budgetPath, EngineCrashLog log, Action restart, Func<long> uptimeMs,
    Func<int, string, List<IEngineKernelThread>>? resolve = null) : IDisposable
{
    internal const int Budget = 1;
    internal const long HourMilliseconds = 3_600_000;
    private static readonly TimeSpan ResolveInterval = TimeSpan.FromSeconds(30);
    private readonly EngineKernelWindow window = new();
    private readonly Func<int, string, List<IEngineKernelThread>> resolveThreads = resolve ?? EngineKernelThread.Resolve;
    private List<IEngineKernelThread> threads = [];
    private TimeSpan nextResolve, retryAt;
    private bool foundOrReported;
    internal bool RestartRequested { get; private set; }

    internal void Reset() => window.Reset();

    internal void RestartFailed()
    {
        RestartRequested = false;
        Reset();
    }

    internal void Sample(TimeSpan sinceSnapshot, int processId)
    {
        if (RestartRequested || sinceSnapshot < retryAt) return;
        if (sinceSnapshot >= nextResolve)
        {
            nextResolve = sinceSnapshot + ResolveInterval;
            Adopt(resolveThreads(processId, threadName));
        }
        if (!foundOrReported && sinceSnapshot >= ResolveInterval)
        {
            log.RecordWatchdogThreadNotFound();
            foundOrReported = true;
        }
        if (window.Observe(sinceSnapshot, ReadKernelTime()) is not { } reading) return;
        Reset();
        var (count, delay) = Reserve(uptimeMs());
        string label = threadName == EngineKernelThread.Fixture ? "fixture" : "dispatch manager";
        log.RecordWatchdog(label, reading.Duration, reading.Fraction, count, delay == 0);
        if (delay != 0) { retryAt = sinceSnapshot + TimeSpan.FromMilliseconds(delay); return; }
        RestartRequested = true;
        restart();
    }

    // The manager can move to another thread of its pool while the old one idles,
    // so the set is looked up again every 30 seconds. The same threads keep the
    // window; a different set starts a new one. An empty lookup keeps live handles.
    private void Adopt(List<IEngineKernelThread> found)
    {
        if (found.Count == 0 || found.Select(t => t.Id).Order().SequenceEqual(threads.Select(t => t.Id).Order()))
            foreach (var thread in found) thread.Dispose();
        else
        {
            ReleaseThreads();
            threads = found;
            window.Reset();
        }
        if (threads.Count > 0) foundOrReported = true;
    }

    private TimeSpan? ReadKernelTime()
    {
        if (threads.Count == 0) return null;
        TimeSpan? total = TimeSpan.Zero;
        foreach (var thread in threads)
            total += thread.ReadKernelTime();
        // A missing counter invalidates the sum. Start a new baseline for the next set.
        if (total == null) ReleaseThreads();
        return total;
    }

    private void ReleaseThreads()
    {
        foreach (var thread in threads) thread.Dispose();
        threads.Clear();
    }

    public void Dispose() { ReleaseThreads(); Reset(); }

    // System uptime spans app launches and is independent of wall-clock edits.
    // After a reboot, charging an old entry against the new boot can only
    // extend the hold. Older hosts could reserve two restarts in one hour.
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
                if (history.Length > 2 || history.Any(t => t < 0)) throw new InvalidDataException();
            }
            catch (FileNotFoundException) { history = []; }
            var recent = history.Select(t => t > uptimeMs ? 0 : t)
                .Where(t => uptimeMs - t < HourMilliseconds).Order().TakeLast(Budget).ToList();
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
