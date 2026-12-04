using System.Diagnostics;
using CodexPacer.Windows;

internal static class EngineKernelWatchdogChecks
{
    private static void Check(bool value, string message)
    {
        if (!value) throw new InvalidOperationException(message);
    }

    internal static void Decisions()
    {
        var window = new EngineKernelWindow();
        KernelReading? At(int seconds, int? kernelMs) => window.Observe(TimeSpan.FromSeconds(seconds),
            kernelMs.HasValue ? TimeSpan.FromMilliseconds(kernelMs.Value) : null);
        for (int i = 0; i <= 5; i++)
            Check(At(i, i * 800) == null, "Five hot seconds cannot trigger");
        // One second at 19.9% splits two hot runs even though their average exceeds 20%.
        for (int i = 0; i < 10; i++)
            Check(At(6 + i, 4199 + i * 200) == null, "A below-threshold second clears the rising edge");
        Check(At(16, 6199) is { } hit && hit.Duration == TimeSpan.FromSeconds(10) && hit.Fraction == .2,
            "Ten seconds exactly at the threshold trigger");
        Check(At(17, 6199) == null, "A cold second clears the falling edge");
        window.Reset();
        for (int i = 0; i <= 10; i++)
        {
            var reading = window.Observe(TimeSpan.FromMilliseconds(1050 * i), TimeSpan.FromMilliseconds(210 * i));
            Check(reading.HasValue == (i == 10), "210 ms in a 1.05-second interval is exactly 20%");
        }

        void FreshWindow(string reason, int baseline, int kernelMs, Action? interrupt = null)
        {
            window.Reset();
            for (int i = 0; i <= 9; i++)
                Check(At(i, 10_000 + i * 200) == null, reason);
            interrupt?.Invoke();
            for (int i = 0; i < 10; i++)
                Check(At(baseline + i, kernelMs + i * 200) == null, reason);
            Check(At(baseline + 10, kernelMs + 2000) != null, reason);
        }
        FreshWindow("Late sample", 11, 13_000);
        FreshWindow("Suspend and resume between ticks", 10, 12_000, window.Reset);
        FreshWindow("Stopped or unreadable counter", 11, 12_200, () => Check(At(10, null) == null, "Missing counter"));
        FreshWindow("Backwards clock", 8, 12_000);
        FreshWindow("Duplicate time", 9, 12_000);
        FreshWindow("Counter reset", 10, 0);

        string root = Directory.CreateTempSubdirectory("pacer-watchdog-").FullName;
        try
        {
            var log = new EngineCrashLog(root, "test");
            string path = Path.Combine(root, "budget.json");
            int calls = 0;
            long uptime = 0;
            EngineKernelWatchdog NewHost() => new(EngineKernelThread.DispatchManager, path, log, () => calls++, () => uptime,
                (_, _) => [new FakeThread(1000)]);
            void High(EngineKernelWatchdog host, long end)
            {
                for (int i = 0; i <= 10; i++)
                {
                    uptime = end - 10_000 + i * 1000;
                    host.Sample(TimeSpan.FromMilliseconds(uptime), 1);
                }
            }
            void HighOnNewHost(long end)
            {
                using var host = NewHost();
                High(host, end);
            }
            using var first = NewHost();
            High(first, 10_000); High(first, 21_000);
            Check(calls == 1, "An in-flight request fires once");
            using var second = NewHost();
            High(second, 25_000); High(second, 36_000);
            var reports = Directory.GetFiles(root, EngineCrashLog.Prefix + "*.txt").Select(File.ReadAllText).ToArray();
            Check(calls == 1 && reports.Length == 2 && reports.Count(s => s.Contains("action: restart requested")) == 1 &&
                reports.Count(s => s.Contains("action: hourly budget exhausted")) == 1, "The second host records one refusal");
            Check(reports.All(s => s.Contains("version: test") && s.Contains("time: ") && s.Contains("thread: dispatch manager") &&
                s.Contains("restart count: 1") && s.Contains("kernel fraction of one core: 1.000") &&
                s.Contains("window seconds: 10.000") && !s.Contains(root)), "Public diagnostic fields on both outcomes");
            File.WriteAllText(path, "[1000,10000]"); // The previous host allowed two reservations.
            HighOnNewHost(40_000);
            Check(calls == 1 && File.ReadAllText(path) == "[10000]", "Carry forward the newest old reservation");
            HighOnNewHost(10_000 + EngineKernelWatchdog.HourMilliseconds - 1);
            Check(calls == 1, "The reservation still counts one millisecond before expiry");
            HighOnNewHost(10_000 + EngineKernelWatchdog.HourMilliseconds);
            Check(calls == 2, "The reservation expires on the hour");
            HighOnNewHost(15_000);
            Check(calls == 2, "An uptime reset cannot erase recent reservations");
            File.WriteAllText(path, "[");
            HighOnNewHost(9_000_000);
            Check(calls == 2, "Corrupt state fails closed");
            CheckResolution(Directory.CreateDirectory(Path.Combine(root, "resolution")).FullName);
        }
        finally { Directory.Delete(root, recursive: true); }
    }

    private sealed class FakeThread(int kernelMsPerRead, int id = 1) : IEngineKernelThread
    {
        internal int Reads, Rate = kernelMsPerRead;
        internal bool Exited, Disposed;
        private long total;
        public int Id => id;
        public TimeSpan? ReadKernelTime()
        {
            Check(!Disposed, "A disposed thread was sampled");
            Reads++;
            total += Rate;
            return Exited ? null : TimeSpan.FromMilliseconds(total);
        }
        public void Dispose() => Disposed = true;
    }

    private static void CheckResolution(string root)
    {
        var log = new EngineCrashLog(root, "test");
        string budget = Path.Combine(root, "budget");
        int calls = 0, resolves = 0;
        string[] Reports() => Directory.GetFiles(root, EngineCrashLog.Prefix + "*.txt");
        var idle = new FakeThread(0);
        using (var missing = new EngineKernelWatchdog("missing", budget, log, () => calls++, () => 0, (_, name) =>
        {
            Check(name == "missing", "The resolver receives the exact name");
            return ++resolves == 4 ? [idle] : [];
        }))
        {
            for (int i = 0; i <= 150; i++)
            {
                missing.Sample(TimeSpan.FromSeconds(i), 1);
                Check(resolves == 1 + i / 30, "Look the thread up every 30 seconds");
                if (i == 29) Check(Reports().Length == 0, "Wait 30 seconds before reporting a missing thread");
                if (i == 30) Check(Reports().Length == 1, "Report at the deadline");
            }
        }
        Check(calls == 0 && idle.Disposed && idle.Reads == 61, "A missing name never triggers and can resolve later");
        Check(File.ReadAllLines(Reports().Single()) is ["Engine kernel watchdog: thread not found, version: test"],
            "One path-free line per engine start");

        var exited = new FakeThread(900);
        var a = new FakeThread(100);
        var b = new FakeThread(100);
        resolves = 0;
        using (var watch = new EngineKernelWatchdog(EngineKernelThread.Fixture, budget, log, () => calls++, () => 40_000,
            (_, _) => ++resolves == 1 ? [exited] : [a, b]))
        {
            for (int i = 0; i <= 40; i++)
            {
                exited.Exited = i >= 10;
                watch.Sample(TimeSpan.FromSeconds(i), 1);
                Check(resolves == 1 + i / 30 && exited.Disposed == (i >= 10), "Throttle re-resolution after thread exit");
                Check(calls == (i == 40 ? 1 : 0), "Two 10% threads need a fresh ten-second window");
            }
        }
        Check(a.Reads == 11 && b.Reads == 11 && a.Disposed && b.Disposed, "Read each cached handle once per tick and close both");
        Check(Reports().Length == 2 && Reports().Any(p => File.ReadAllText(p).Contains("thread: fixture")),
            "Record the fixture label");

        // The same thread found again keeps its window: hot intervals end at 26–35 s, so the trigger lands at 35 s, not 40 s.
        var kept = new FakeThread(0, 5);
        var again = new List<FakeThread>();
        calls = 0;
        File.Delete(budget);
        using (var watch = new EngineKernelWatchdog(EngineKernelThread.Fixture, budget, log, () => calls++, () => 80_000,
            (_, _) => { if (again.Count == 0 && kept.Reads == 0) return [kept]; var copy = new FakeThread(0, 5); again.Add(copy); return [copy]; }))
        {
            for (int i = 0; i <= 35; i++)
            {
                if (i == 26) kept.Rate = 900;
                watch.Sample(TimeSpan.FromSeconds(i), 1);
                Check(calls == (i == 35 ? 1 : 0), "An unchanged thread set keeps its window across a lookup");
            }
        }
        Check(again.Count == 1 && again[0].Disposed && again[0].Reads == 0 && kept.Disposed, "A duplicate handle is closed unread");

        // A new busy thread replaces an idle one that is still alive, with a fresh window.
        var idleManager = new FakeThread(0, 6);
        var busyManager = new FakeThread(900, 7);
        calls = 0;
        File.Delete(budget);
        using (var watch = new EngineKernelWatchdog(EngineKernelThread.Fixture, budget, log, () => calls++, () => 120_000,
            (_, _) => idleManager.Reads == 0 ? [idleManager] : [busyManager]))
        {
            for (int i = 0; i <= 40; i++)
            {
                watch.Sample(TimeSpan.FromSeconds(i), 1);
                Check(idleManager.Disposed == (i >= 30), "The idle thread is released when the set changes");
                Check(calls == (i == 40 ? 1 : 0), "The new thread needs its own ten-second window");
            }
        }
    }

    internal static async Task Engine(string executable, bool burn)
    {
        string root = Directory.CreateTempSubdirectory("pacer-kernel-engine-").FullName;
        try
        {
            await using var client = new EngineClient();
            Check(client.ProcessId == null, "A stopped engine has no threads to sample");
            var firstSnapshot = new TaskCompletionSource<Stopwatch>(TaskCreationOptions.RunContinuationsAsynchronously);
            client.Snapshot += _ => firstSnapshot.TrySetResult(Stopwatch.StartNew());
            await client.StartAsync(executable, true, "en", referenceFixture: true, kernelTimeFixture: burn);
            var clock = await firstSnapshot.Task.WaitAsync(TimeSpan.FromSeconds(15));
            Check(client.LatestSnapshot?.Demo == true, "The real engine sent its first snapshot");
            int pid = client.ProcessId!.Value;
            string name = burn ? EngineKernelThread.Fixture : EngineKernelThread.DispatchManager;
            TimeSpan? found = null, requested = null;
            int calls = 0;
            using var watch = new EngineKernelWatchdog(name, Path.Combine(root, "budget"), new(root, "test"),
                () => { calls++; requested = clock.Elapsed; }, () => Environment.TickCount64, (processId, description) =>
                {
                    var started = Stopwatch.GetTimestamp();
                    var matches = EngineKernelThread.Resolve(processId, description);
                    var cost = Stopwatch.GetElapsedTime(started);
                    if (matches.Count > 0) found = clock.Elapsed;
                    Console.WriteLine($"Resolved {matches.Count} matching thread(s) in {cost.TotalMilliseconds:F2} ms");
                    return matches;
                });
            while (true)
            {
                Check(!client.IsConnectionClosed, "The engine stayed connected during sampling");
                watch.Sample(clock.Elapsed, pid);
                if (burn && clock.Elapsed.TotalSeconds >= 14) break;
                if (!burn && (found.HasValue ? clock.Elapsed - found.Value >= TimeSpan.FromSeconds(12) :
                    clock.Elapsed.TotalSeconds >= 15)) break;
                await Task.Delay(EngineKernelWindow.Interval);
            }
            Check(found?.TotalSeconds <= 15, "The named thread must be found within 15 seconds of the first snapshot");
            if (burn)
            {
                Check(calls == 1 && requested?.TotalSeconds <= 14, "The kernel fixture requests exactly one restart within 14 seconds");
                Console.WriteLine($"Fixture requested restart after {requested!.Value.TotalSeconds:F2} s");
            }
            else
            {
                Check(calls == 0, "The healthy manager ran for 12 seconds without requesting a restart");
                var fixture = EngineKernelThread.Resolve(pid, EngineKernelThread.Fixture);
                foreach (var thread in fixture) thread.Dispose();
                Check(fixture.Count == 0, "The healthy engine has no kernel fixture thread");
            }
        }
        finally { Directory.Delete(root, recursive: true); }
    }

    internal static async Task ClientGate(string executable)
    {
        foreach (bool demo in new[] { false, true })
        {
            await using var client = new EngineClient();
            try { await client.StartAsync(executable, demo, "en", kernelTimeFixture: true); }
            catch (ArgumentException) { continue; }
            throw new InvalidOperationException("The client admitted the fixture without reference inputs");
        }
    }

    internal static async Task EngineGate(string executable)
    {
        // Bypass the host gate. Rejection precedes hello and initialization.
        foreach (string options in new[] { "", "--demo", "--reference-fixture" })
        {
            var start = new ProcessStartInfo(Path.GetFullPath(executable)) { UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true };
            if (options.Length > 0) start.ArgumentList.Add(options);
            start.ArgumentList.Add("--kernel-time-fixture");
            using var child = Process.Start(start)!;
            try
            {
                await child.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(4));
                Check(child.ExitCode == 0 && await child.StandardOutput.ReadToEndAsync() == "",
                    "The engine rejects unscoped kernel fixtures before hello");
            }
            finally { if (!child.HasExited) { child.Kill(); await child.WaitForExitAsync(); } }
        }
    }
}
