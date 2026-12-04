"""Measure a live engine without recording protocol bodies or source paths."""
import argparse
import ctypes
from ctypes import wintypes
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import time


def cpu_seconds(process):
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel.GetProcessTimes.argtypes = [wintypes.HANDLE] + [ctypes.POINTER(wintypes.FILETIME)] * 4
    kernel.GetProcessTimes.restype = wintypes.BOOL
    values = [wintypes.FILETIME() for _ in range(4)]
    if not kernel.GetProcessTimes(wintypes.HANDLE(int(process._handle)), *(ctypes.byref(value) for value in values)):
        raise ctypes.WinError(ctypes.get_last_error())
    return sum((value.dwHighDateTime << 32) + value.dwLowDateTime for value in values[2:]) / 10_000_000


def check(engine, seconds, output, real_data=False, quota=False, read_only=False, isolated=False):
    if isolated and real_data:
        raise ValueError("Choose either real data or isolated homes")
    if quota and not real_data:
        raise ValueError("Quota diagnostics require read-only real-data mode")
    if os.name != "nt" or seconds < 120:
        raise ValueError("Run on Windows for at least 120 seconds")
    with tempfile.TemporaryDirectory(prefix="pacer-idle-") as temporary:
        root = Path(temporary)
        homes = {}
        for provider, folder in (("codex", "sessions"), ("claude", "projects"), ("deepseek", "sessions")):
            home = root / provider
            (home / folder).mkdir(parents=True)
            homes[provider + "Home"] = str(home)
        if real_data:
            if seconds < 300:
                raise ValueError("Real-data checks run for at least five minutes")
            user_home = Path.home()
            homes = {provider + "Home": str(Path(os.environ.get(variable) or user_home / folder))
                     for provider, variable, folder in (("codex", "CODEX_HOME", ".codex"),
                         ("claude", "CLAUDE_CONFIG_DIR", ".claude"), ("deepseek", "DSH_HOME", ".dsh"))}
        env = None
        if isolated:
            from engine_diagnostics import isolated_environment, Sampler
            env = isolated_environment(root)
            read_only = True
        launched = time.monotonic()
        process = subprocess.Popen([str(engine)] + (["--read-only-diagnostics"] if real_data or read_only else []) + (["--quota-diagnostics"] if quota else []), stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                   creationflags=subprocess.CREATE_NO_WINDOW, env=env, cwd=root if isolated else None)
        hello, ready = threading.Event(), threading.Event()
        counts = {"frames": 0, "stderrBytes": 0, "protocolErrors": 0, "shutdownReplies": 0}
        quota_counts = {}
        measuring = threading.Event()
        last_running = 0
        sample = {"snapshots": 0, "runningMin": 0, "runningMax": 0, "streamingSnapshots": 0}
        first_snapshot = None

        def drain():
            nonlocal last_running, first_snapshot
            for line in process.stdout:
                counts["frames"] += 1
                try:
                    message = json.loads(line)
                    if message.get("type") == "hello":
                        hello.set()
                    if message.get("type") == "snapshot":
                        if first_snapshot is None:
                            first_snapshot = time.monotonic() - launched
                        running = message.get("runningCount", 0)
                        last_running = running if type(running) is int and running >= 0 else 0
                        if measuring.is_set():
                            sample["snapshots"] += 1
                            sample["runningMin"] = min(sample["runningMin"], last_running)
                            sample["runningMax"] = max(sample["runningMax"], last_running)
                            rate = message.get("totalTokensPerSecond")
                            if message.get("rateIsFresh") is True and type(rate) in (int, float) and rate > 0:
                                sample["streamingSnapshots"] += 1
                        ready.set()
                    if message.get("type") == "error":
                        counts["protocolErrors"] += 1
                    if message.get("type") == "result" and message.get("id") == "shutdown" and message.get("ok") is True:
                        counts["shutdownReplies"] += 1
                except (ValueError, TypeError):
                    counts["protocolErrors"] += 1

        def discard_stderr():
            for data in process.stderr:
                counts["stderrBytes"] += len(data)
                if quota:
                    try:
                        message = json.loads(data)
                        if message.get("type") == "quotaReadDiagnostics":
                            for category in ("attempts", "successes", "failures", "connections"):
                                values = message.get(category, {})
                                quota_counts[category] = {provider: count for provider, count in values.items()
                                    if provider in ("codex", "claude", "deepseek") and type(count) is int and count >= 0}
                    except (ValueError, TypeError, AttributeError):
                        pass

        def send(method, params=None):
            message = {"protocolVersion": 1, "id": method, "method": method}
            if params is not None:
                message["params"] = params
            process.stdin.write(json.dumps(message).encode() + b"\n")
            process.stdin.flush()

        readers = [threading.Thread(target=drain, daemon=True), threading.Thread(target=discard_stderr, daemon=True)]
        for reader in readers:
            reader.start()
        try:
            if not hello.wait(15):
                raise RuntimeError("Engine hello timed out")
            parameters = dict(homes, enabledProviders=["codex", "claude", "deepseek"], expanded=False,
                hideProjects=True, webAvailable=False)
            if isolated:
                # Older engines bind Claude's shared telemetry port even in diagnostic mode.
                parameters.update(enabledProviders=["codex", "deepseek"], monitorSSH=False, monitorWSL=False, monitorDurable=False)
            if not quota:
                parameters["codexExecutable"] = str(root / "missing-codex.exe")
            send("initialize", parameters)
            if not ready.wait(15):
                raise RuntimeError("Engine initialization timed out")
            if quota:
                # Make the injected passive-only Claude client available. It has
                # no browser bridge, credential provider or HTTP transport.
                send("setClaudeWebHost", {"webAvailable": True})
            time.sleep(5)
            if isolated:
                sampler = Sampler(process.pid, int(process._handle))
                sampler.sample()
            started, cpu_started = time.monotonic(), cpu_seconds(process)
            sample["runningMin"] = sample["runningMax"] = last_running
            measuring.set()
            print(f"Measuring initialized engine for {seconds} seconds; protocol bodies are discarded.", flush=True)
            until = time.monotonic() + seconds
            while time.monotonic() < until:
                time.sleep(min(10, max(0, until - time.monotonic())))
            elapsed, cpu = time.monotonic() - started, cpu_seconds(process) - cpu_started
            measuring.clear()
            if isolated:
                idle_counters = sampler.sample()
            if process.poll() is not None:
                raise RuntimeError("Engine exited during idle measurement")
            if not real_data:
                # Only the isolated empty-home check changes a source.
                replacement = root / "codex-replacement"
                (replacement / "sessions").mkdir(parents=True)
                send("configure", {"codexHome": str(replacement)})
                time.sleep(1)
            shutdown = time.monotonic()
            send("shutdown")
            process.wait(timeout=3)
            shutdown = time.monotonic() - shutdown
            for reader in readers:
                reader.join(timeout=2)
            result = {"wallSeconds": round(elapsed, 3), "cpuSeconds": round(cpu, 4),
                "oneCorePercent": round(cpu / elapsed * 100, 3),
                "hostPercent": round(cpu / elapsed / (os.cpu_count() or 1) * 100, 3),
                "logicalProcessors": os.cpu_count(), "shutdownSeconds": round(shutdown, 4),
                "exitCode": process.returncode, "isolatedEmptyHomes": not real_data, "readOnlyRealData": real_data,
                "sourceMutationsRequested": not real_data, **counts}
            result["readOnlyDiagnostics"] = real_data or read_only
            if isolated:
                result["isolatedEnvironment"] = True
                result["firstSnapshotSeconds"] = round(first_snapshot, 4)
                result.update({k: idle_counters[k] for k in ("workingSetMiB", "threads", "handles", "namedRootWorkers")})
            result["measured"] = dict(sample)
            if quota:
                result["quotaReads"] = quota_counts
                if not quota_counts:
                    raise RuntimeError("Engine did not return numeric quota diagnostics")
            if output:
                output.parent.mkdir(parents=True, exist_ok=True)
                output.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
            print(json.dumps(result, sort_keys=True), flush=True)
            if process.returncode or counts["protocolErrors"] or counts["shutdownReplies"] != 1 or shutdown > 1:
                raise RuntimeError("Engine protocol or bounded shutdown check failed")
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=5)
            for stream in (process.stdin, process.stdout, process.stderr):
                stream.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--engine", required=True, type=Path)
    parser.add_argument("--seconds", type=int, default=120)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--real-data", action="store_true", help="Read actual provider homes; disable persistence and, unless --quota is set, quota clients")
    parser.add_argument("--quota", action="store_true", help="Include read-only quota/balance clients, no history or credential writes; record numeric refresh counts")
    parser.add_argument("--read-only", action="store_true", help="Disable persistence and quota clients for isolated source fixtures too")
    parser.add_argument("--isolated", action="store_true", help="Use a temporary profile, read-only Codex and DeepSeek, and no remote sources")
    args = parser.parse_args()
    check(args.engine.resolve(), args.seconds, args.output, args.real_data, args.quota, args.read_only, args.isolated)
