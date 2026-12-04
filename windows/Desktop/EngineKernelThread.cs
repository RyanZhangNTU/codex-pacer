using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace CodexPacer.Windows;

internal interface IEngineKernelThread : IDisposable
{
    int Id { get; }
    TimeSpan? ReadKernelTime();
}

internal sealed class EngineKernelThread(int id, SafeWaitHandle handle) : IEngineKernelThread
{
    public int Id => id;
    internal const string DispatchManager = "com.apple.root.user-interactive-qos.overcommit";
    internal const string Fixture = "Kernel time fixture";

    internal static List<IEngineKernelThread> Resolve(int processId, string name)
    {
        var matches = new List<IEngineKernelThread>();
        try
        {
            // A fresh Process gets a fresh thread list. Verify the owner after OpenThread
            // because Windows can reuse a thread ID between enumeration and open.
            using var process = Process.GetProcessById(processId);
            foreach (ProcessThread entry in process.Threads)
            {
                using (entry)
                {
                    var thread = OpenThread(ThreadQueryLimitedInformation, false, entry.Id);
                    if (!thread.IsInvalid && GetProcessIdOfThread(thread) == processId && HasName(thread, name))
                        matches.Add(new EngineKernelThread(entry.Id, thread));
                    else
                        thread.Dispose();
                }
            }
        }
        catch (Exception e) when (e is ArgumentException or InvalidOperationException or Win32Exception)
        {
            // The process can exit before Windows returns its threads.
            foreach (var thread in matches) thread.Dispose();
            matches.Clear();
        }
        return matches;
    }

    private static bool HasName(SafeWaitHandle thread, string name)
    {
        if (GetThreadDescription(thread, out var description) < 0) return false;
        try { return Marshal.PtrToStringUni(description) == name; }
        finally { LocalFree(description); }
    }

    public TimeSpan? ReadKernelTime() =>
        GetThreadTimes(handle, out _, out long exited, out long kernel, out _) && exited == 0
            ? TimeSpan.FromTicks(kernel) : null;

    public void Dispose() => handle.Dispose();

    private const uint ThreadQueryLimitedInformation = 0x0800;
    [DllImport("kernel32.dll")]
    private static extern SafeWaitHandle OpenThread(uint access, bool inherit, int threadId);
    [DllImport("kernel32.dll")]
    private static extern int GetProcessIdOfThread(SafeWaitHandle thread);
    [DllImport("kernel32.dll")]
    private static extern int GetThreadDescription(SafeWaitHandle thread, out IntPtr description);
    [DllImport("kernel32.dll")]
    private static extern IntPtr LocalFree(IntPtr memory);
    [DllImport("kernel32.dll")]
    private static extern bool GetThreadTimes(SafeWaitHandle thread, out long created, out long exited,
        out long kernel, out long user);
}
