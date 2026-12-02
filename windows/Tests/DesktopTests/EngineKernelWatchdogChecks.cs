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
        KernelReading? At(double seconds, double? kernel) => window.Observe(TimeSpan.FromSeconds(seconds),
            kernel.HasValue ? TimeSpan.FromSeconds(kernel.Value) : null);
        Check(At(0, 5) == null && At(1, 5.9) == null && At(2, 6.29) == null,
            "One below-threshold interval clears the rising edge");
        Check(At(3, 6.69) == null && At(4, 7.09) is { } hit && Math.Abs(hit.Fraction - .4) < .000001,
            "The threshold includes equality across a whole two seconds");
        Check(At(8, 12) == null && At(9, 13) == null, "A delayed tick starts a fresh window");
        window.Reset(); // suspend, update or restart between ticks
        Check(At(10, 14) == null && At(11, 15) == null, "The first tick after resume establishes a baseline");
        Check(At(12, null) == null && At(13, 17) == null && At(14, 18) == null, "Stopped or unreadable counter");
        Check(At(13, 19) == null && At(14, 20) == null, "A backwards clock discards earlier samples");
        Check(At(14, 21) == null && At(15, 22) == null && At(16, 1) == null, "Duplicate time and counter reset");

        string root = Directory.CreateTempSubdirectory("pacer-watchdog-").FullName;
        try
        {
            var log = new EngineCrashLog(root, "test");
            string path = Path.Combine(root, "budget.json");
            int calls = 0;
            EngineKernelWatchdog NewHost() => new(path, log, () => calls++);
            static void High(EngineKernelWatchdog host, long end)
            {
                for (int i = 0; i <= 2; i++)
                    host.Sample(TimeSpan.FromMilliseconds(end - 2000 + i * 1000), TimeSpan.FromSeconds(i), end - 2000 + i * 1000);
            }
            var first = NewHost();
            High(first, 10_000); High(first, 15_000);
            Check(calls == 1, "An in-flight request fires once");
            High(NewHost(), 20_000);
            var third = NewHost();
            High(third, 25_000); High(third, 30_000);
            var reports = Directory.GetFiles(root, EngineCrashLog.Prefix + "*.txt").Select(File.ReadAllText).ToArray();
            Check(calls == 2 && reports.Length == 3 && reports.Count(s => s.Contains("hourly budget exhausted")) == 1,
                "The third host records the exhausted budget once");
            Check(reports.Any(s => s.Contains("restart count: 2") && s.Contains("kernel fraction of one core: 1.000") &&
                s.Contains("window seconds: 2.000") && !s.Contains(root)), "Public diagnostic fields");
            High(NewHost(), 10_000 + EngineKernelWatchdog.HourMilliseconds - 1);
            Check(calls == 2, "The oldest reservation still counts one millisecond before expiry");
            High(NewHost(), 10_000 + EngineKernelWatchdog.HourMilliseconds);
            Check(calls == 3, "Only the oldest reservation expires on the hour");
            High(NewHost(), 3_000);
            Check(calls == 3, "An uptime reset cannot erase recent reservations");
            File.WriteAllText(path, "[");
            High(NewHost(), 9_000_000);
            Check(calls == 3, "Corrupt state fails closed");
        }
        finally { Directory.Delete(root, recursive: true); }
    }

    internal static async Task Engine(string executable, bool burn)
    {
        string root = Directory.CreateTempSubdirectory("pacer-kernel-engine-").FullName;
        try
        {
            int calls = 0;
            var watch = new EngineKernelWatchdog(Path.Combine(root, "budget"), new(root, "test"), () => calls++);
            await using var client = new EngineClient();
            Check(client.KernelTime() == null, "A stopped engine has no sample");
            await client.StartAsync(executable, true, "en", referenceFixture: true, kernelTimeFixture: burn);
            Check(client.LatestSnapshot?.Demo == true, "The real engine sent its first snapshot");
            var clock = Stopwatch.StartNew();
            do
            {
                watch.Sample(clock.Elapsed, client.KernelTime(), Environment.TickCount64);
                await Task.Delay(EngineKernelWindow.Interval);
            } while (clock.Elapsed < TimeSpan.FromSeconds(8));
            Check(calls == (burn ? 1 : 0), burn ? "The kernel fixture must request exactly one restart" :
                "An idle reference engine must complete without a restart");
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
            var start = new ProcessStartInfo(executable) { UseShellExecute = false, CreateNoWindow = true,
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
