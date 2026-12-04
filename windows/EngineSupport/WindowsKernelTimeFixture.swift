#if os(Windows)
import WinSDK

/// Test-only kernel load for the host's kernel-time watchdog.
///
/// The engine starts it only with `--kernel-time-fixture` together with demo
/// mode and `--reference-fixture`, so a normal launch can never run it. One
/// private thread asks Windows for its own times in a loop, which the host
/// reads as kernel time; the deadline also bounds a run whose restart
/// callback is a test spy.
enum WindowsKernelTimeFixture {
    static func start() {
        WindowsThread.start(name: "Kernel time fixture") {
            let deadline = GetTickCount64() + 30_000
            let thread = GetCurrentThread()
            var created = FILETIME(), exited = FILETIME(), kernel = FILETIME(), user = FILETIME()
            while GetTickCount64() < deadline {
                if !GetThreadTimes(thread, &created, &exited, &kernel, &user) { break }
            }
        }
    }
}
#endif
