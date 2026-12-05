"""Read Windows process counters and time WCT on one sleeping probe thread."""
import ctypes as c
from ctypes import wintypes as w
from collections import Counter
from contextlib import contextmanager
import os
from pathlib import Path
import re
import statistics
import threading
import time


def isolated_environment(root):
    # Keep the system variables Foundation needs. Provider and proxy settings
    # come exclusively from the fixture. Runtime DLLs ship beside the engine.
    system = ("SystemRoot", "WINDIR", "COMSPEC", "OS", "NUMBER_OF_PROCESSORS", "PROCESSOR_ARCHITECTURE",
              "ProgramFiles", "ProgramFiles(x86)", "ProgramW6432", "ProgramData", "ALLUSERSPROFILE", "PATHEXT")
    env = {k: os.environ[k] for k in system if k in os.environ}
    for key, part in {"HOME": "profile", "USERPROFILE": "profile", "APPDATA": "roaming",
                      "LOCALAPPDATA": "local", "TEMP": "tmp", "TMP": "tmp", "CODEX_HOME": "codex",
                      "CLAUDE_CONFIG_DIR": "claude", "DSH_HOME": "deepseek", "WORKBUDDY_CONFIG_DIR": "workbuddy",
                      "WORKBUDDY_AI_CONFIG_DIR": "workbuddy-ai", "ANTIGRAVITY_CONFIG_DIR": "antigravity"}.items():
        folder = root / part
        folder.mkdir(exist_ok=True)
        env[key] = str(folder)
    env["KIMI_CODE_HOME"] = str(root / "kimi-code")
    env["ZCODE_CONFIG_DIR"] = str(root / "zcode")
    env.update(HOMEDRIVE=root.drive, HOMEPATH=str(root / "profile")[len(root.drive):],
               PATH=str(Path(env["SystemRoot"]) / "System32"))
    return env


def api(dll, name, result, *args):
    function = getattr(c.WinDLL(dll, use_last_error=True), name)
    function.restype, function.argtypes = result, args
    return function


class ThreadEntry(c.Structure):
    _fields_ = [(name, w.DWORD) for name in
                ("size", "usage", "tid", "pid", "basePriority", "deltaPriority", "flags")]


class Memory(c.Structure):
    _fields_ = [("size", w.DWORD), ("faults", w.DWORD)] + [
        (name, c.c_size_t) for name in ("peak", "workingSet", "peakPaged", "paged",
                                        "peakNonpaged", "nonpaged", "pagefile", "peakPagefile")]


class Performance(c.Structure):
    _fields_ = [("size", w.DWORD)] + [(name, c.c_size_t) for name in (
        "commit", "limit", "peak", "physical", "available", "cache", "kernel", "paged", "nonpaged",
        "pageSize")] + [(name, w.DWORD) for name in ("handles", "processes", "threads")]


P = c.POINTER
kernel = "kernel32"
open_process = api(kernel, "OpenProcess", w.HANDLE, w.DWORD, w.BOOL, w.DWORD)
open_thread = api(kernel, "OpenThread", w.HANDLE, w.DWORD, w.BOOL, w.DWORD)
owner = api(kernel, "GetProcessIdOfThread", w.DWORD, w.HANDLE)
close = api(kernel, "CloseHandle", w.BOOL, w.HANDLE)
snapshot = api(kernel, "CreateToolhelp32Snapshot", w.HANDLE, w.DWORD, w.DWORD)
first = api(kernel, "Thread32First", w.BOOL, w.HANDLE, P(ThreadEntry))
following = api(kernel, "Thread32Next", w.BOOL, w.HANDLE, P(ThreadEntry))
thread_name = api(kernel, "GetThreadDescription", w.LONG, w.HANDLE, P(w.LPWSTR))
local_free = api(kernel, "LocalFree", w.HANDLE, w.HANDLE)
thread_times = api(kernel, "GetThreadTimes", w.BOOL, w.HANDLE, *[P(c.c_uint64)] * 4)
process_times = api(kernel, "GetProcessTimes", w.BOOL, w.HANDLE, *[P(c.c_uint64)] * 4)
handle_count = api(kernel, "GetProcessHandleCount", w.BOOL, w.HANDLE, P(w.DWORD))
wait = api(kernel, "WaitForSingleObject", w.DWORD, w.HANDLE, w.DWORD)
memory_info = api("psapi", "GetProcessMemoryInfo", w.BOOL, w.HANDLE, P(Memory), w.DWORD)
performance = api("psapi", "GetPerformanceInfo", w.BOOL, P(Performance), w.DWORD)
MANAGER = "com.apple.root.libdispatch-manager"
SHARED_MANAGER_ROOT = "com.apple.root.user-interactive-qos.overcommit"
ROOT = re.compile(r"com\.apple\.root\.(maintenance|background|utility|default|user-initiated|user-interactive)-qos")


def check(result):
    if not result:
        raise c.WinError(c.get_last_error())


@contextmanager
def owned(handle):
    check(handle and handle != w.HANDLE(-1).value)
    try:
        yield handle
    finally:
        close(handle)


def times(query, handle):
    values = [c.c_uint64() for _ in range(4)]
    check(query(handle, *(c.byref(value) for value in values)))
    return values[0].value, values[2].value, values[3].value


def description(thread):
    pointer = w.LPWSTR()
    if thread_name(thread, c.byref(pointer)) < 0:
        return "unknown"
    try:
        name = pointer.value or ""
        if name == MANAGER or ROOT.fullmatch(name.removesuffix(".overcommit")) or name in (
                "Pacer stdin", "Pacer protocol", "Claude telemetry", "WinHTTP request", "Claude cloud stream"):
            return name
        return "other" if name else "unnamed"
    finally:
        local_free(c.cast(pointer, w.HANDLE))


def threads(pid):
    records, count = {}, 0
    with owned(snapshot(4, 0)) as table:  # TH32CS_SNAPTHREAD
        entry = ThreadEntry(size=c.sizeof(ThreadEntry))
        check(first(table, c.byref(entry)))
        while True:
            if entry.pid == pid:
                count += 1
                handle = open_thread(0x0800, False, entry.tid)  # THREAD_QUERY_LIMITED_INFORMATION
                if handle:
                    with owned(handle):
                        if owner(handle) == pid:
                            created, ticks, _ = times(thread_times, handle)
                            records[entry.tid, created] = (description(handle), ticks)
            if not following(table, c.byref(entry)):
                if c.get_last_error() != 18:  # ERROR_NO_MORE_FILES
                    raise c.WinError(c.get_last_error())
                break
    return count, records


class Sampler:
    def __init__(self, pid, handle):
        self.pid, self.handle = pid, handle
        self.previous = {}
        self.last = None

    def sample(self):
        state = wait(self.handle, 0)
        if state != 258:  # WAIT_TIMEOUT means the process is still running.
            if state == 0:
                raise RuntimeError("The sampled process exited")
            raise c.WinError(c.get_last_error())
        _, kernel_ticks, user_ticks = times(process_times, self.handle)
        memory, handles = Memory(size=c.sizeof(Memory)), w.DWORD()
        check(memory_info(self.handle, c.byref(memory), memory.size))
        check(handle_count(self.handle, c.byref(handles)))
        count, current = threads(self.pid)
        now = time.monotonic()
        stamp = (now, kernel_ticks, user_ticks)
        previous, self.previous = self.previous, current
        last, self.last = self.last, stamp
        if last is None:
            return None
        elapsed = now - last[0]
        hot, candidates = [], []
        roots = Counter(name for name, _ in current.values() if ROOT.fullmatch(name))
        # Without pthread root queues, dispatch's manager occupies a worker
        # on the user-interactive overcommit root for its entire event loop.
        manager_root = MANAGER if any(name == MANAGER for name, _ in current.values()) else SHARED_MANAGER_ROOT
        for key, (name, ticks) in current.items():
            delta = ticks - previous.get(key, ("", 0))[1]
            ms = delta / 10_000
            if name == manager_root:
                candidates.append(dict(tid=key[0], kernelMs=ms, continuous=key in previous and previous[key][0] == name))
            if delta:
                hot.append((ms, key[0], name))
        unique = candidates[0] if len(candidates) == 1 and candidates[0]["continuous"] else None
        return dict(seconds=round(elapsed, 4), kernelMs=(kernel_ticks - last[1]) / 10_000,
                    userMs=(user_ticks - last[2]) / 10_000, threads=count, handles=handles.value,
                    workingSetMiB=round(memory.workingSet / 2**20, 2), unreadThreads=count - len(current),
                    namedRootWorkers=sum(roots.values()), workersByRoot=dict(roots),
                    managerRoot=manager_root, managerCandidates=candidates,
                    managerTid=unique["tid"] if unique else None, managerKernelMs=unique["kernelMs"] if unique else None,
                    hot=[dict(tid=tid, name=name, kernelMs=ms)
                                                  for ms, tid, name in sorted(hot, reverse=True)[:4]])


def ambient():
    info = Performance(size=c.sizeof(Performance))
    check(performance(c.byref(info), info.size))
    dll = "advapi32"
    begin = api(dll, "OpenThreadWaitChainSession", w.HANDLE, w.DWORD, c.c_void_p)
    end = api(dll, "CloseThreadWaitChainSession", None, w.HANDLE)
    query = api(dll, "GetThreadWaitChain", w.BOOL, w.HANDLE, c.c_size_t, w.DWORD, w.DWORD,
                P(w.DWORD), c.c_void_p, P(w.BOOL))
    # The larger WCT node union member contains 128 WCHARs, a LARGE_INTEGER and a BOOL.
    class Node(c.Structure):
        _fields_ = [("kind", w.DWORD), ("status", w.DWORD), ("name", w.WCHAR * 128),
                    ("timeout", c.c_int64), ("alertable", w.BOOL)]
    nodes = (Node * 16)()
    done = threading.Event()
    worker = threading.Thread(target=done.wait)
    session = begin(0, None)
    check(session)
    try:
        worker.start()
        durations = []
        for _ in range(9):
            count, cycle = w.DWORD(len(nodes)), w.BOOL()
            start = time.perf_counter()
            check(query(session, 0, 0, worker.native_id, c.byref(count), nodes, c.byref(cycle)))
            durations.append((time.perf_counter() - start) * 1000)
        return dict(systemThreads=info.threads, systemHandles=info.handles, medianWctMs=round(statistics.median(durations), 3))
    finally:
        done.set()
        if worker.ident is not None:
            worker.join()
        end(session)
