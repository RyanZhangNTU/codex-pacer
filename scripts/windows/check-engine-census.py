"""Sample an engine by PID, run an offline fixture, or measure local WCT latency."""
import argparse
from bisect import bisect_right
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import sqlite3
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import uuid

from engine_diagnostics import ambient, isolated_environment, open_process, owned, process_times, Sampler, times


PROVIDERS = ("codex", "deepseek", "antigravity", "workbuddy")


def append(path, value):
    with path.open("ab") as out:
        out.write(json.dumps(value, separators=(",", ":")).encode() + b"\n")


def fixture(root, stack, heavy):
    # Use the same four provider formats for each run. DeepSeek writes independent zstd frames.
    from compression import zstd
    date = datetime.now(timezone.utc)
    day = root / "codex/sessions" / date.strftime("%Y/%m/%d")
    spool = root / "codex/pacer/hooks/events.jsonl"
    day.mkdir(parents=True)
    spool.parent.mkdir(parents=True)
    rollouts = []
    for index in range(256 if heavy else 32):
        session = str(uuid.UUID(int=index + 1))
        rollout = day / f"rollout-{date:%Y-%m-%dT%H-%M-%S}-{session}.jsonl"
        append(rollout, dict(timestamp=date.isoformat(), type="session_meta", payload=dict(id=session)))
        append(spool, dict(v=1, hook=1, at=time.time(), event="UserPromptSubmit", thread=session,
                           transcript=str(rollout), turn=None))
        rollouts.append((session, rollout))
    log = root / "deepseek/sessions/fixture" / session / "session.v4.jsonl.zstd"
    log.parent.mkdir(parents=True)

    def compressed(row):
        with log.open("ab") as stream:
            stream.write(zstd.compress(json.dumps(row, separators=(",", ":")).encode() + b"\n"))
    compressed(dict(type="session", version=4, id="session-" + session, createdAt=int(time.time() * 1000)))
    account = root / "workbuddy/storage/skeleton/account-snapshot.json"
    account.parent.mkdir(parents=True)
    account.write_text(json.dumps({"primary": {"version": 1, "uid": session}}), encoding="utf-8")
    buddy = stack.enter_context(closing(sqlite3.connect(root / "workbuddy/workbuddy.db")))
    buddy.execute("PRAGMA journal_mode=WAL")
    buddy.execute("""CREATE TABLE sessions(id TEXT PRIMARY KEY, user_id TEXT, status TEXT, updated_at INTEGER,
        deleted_at INTEGER, transport TEXT, visibility TEXT, is_playground INTEGER, is_background_automation INTEGER, title TEXT)""")
    gravity = stack.enter_context(closing(sqlite3.connect(root / "antigravity/conversation_summaries.db")))
    gravity.execute("PRAGMA journal_mode=WAL")
    gravity.execute("""CREATE TABLE conversation_summaries(conversation_id TEXT PRIMARY KEY, title TEXT, step_count INTEGER,
        last_modified_time TEXT, status TEXT, parent_conversation_id TEXT, nesting_depth INTEGER, last_user_input_time TEXT,
        not_fully_idle INTEGER, last_user_input_step_index INTEGER, preview TEXT, raw_summary BLOB)""")

    def grow(index):
        stamp = datetime.now(timezone.utc).isoformat()
        ms = int(time.time() * 1000)
        turn = str(uuid.UUID(int=index + 100))
        task, path = rollouts[index % len(rollouts)] if heavy else rollouts[-1]
        append(path, dict(timestamp=stamp, type="event_msg", payload=dict(type="task_started", turn_id=turn)))
        append(spool, dict(v=1, hook=1, at=ms / 1000, event="UserPromptSubmit", thread=task,
                           transcript=str(path), turn=turn))
        compressed(dict(type="turn/start", seq=index + 1, time=ms, data=dict(turn=index + 1)))
        with buddy:
            buddy.execute("INSERT OR REPLACE INTO sessions VALUES (?,?,?,?,NULL,'local',NULL,0,0,'fixture')",
                          (task, session, "working" if index % 2 else "planning", ms))
        with gravity:
            gravity.execute("""INSERT OR REPLACE INTO conversation_summaries VALUES
                (?, 'fixture', ?, ?, 'CASCADE_RUN_STATUS_RUNNING', '', 0, ?, 1, -1, '', NULL)""",
                            (task, index + 1, stamp, stamp))
    seeded = 256 if heavy else 1
    for index in range(seeded):
        grow(index)
    return lambda index: grow(seeded - 1 + index)


def rolling_kernel_peaks(samples, lower):
    """Maxima of the interpolated cumulative counter over complete windows."""
    stamps, ticks = zip(*samples)

    def counter(at):
        i = bisect_right(stamps, at) - 1
        if i == len(stamps) - 1:
            return ticks[i]
        return ticks[i] + (ticks[i + 1] - ticks[i]) * (at - stamps[i]) / (stamps[i + 1] - stamps[i])

    peaks = {}
    for width in (2, 4, 6, 10, 20):
        # The slope changes when either edge crosses a measured timestamp.
        lefts = [lower, stamps[-1] - width, *stamps, *(s - width for s in stamps)]
        deltas = [counter(t + width) - counter(t) for t in lefts if lower <= t <= stamps[-1] - width]
        peaks[str(width)] = round(max(deltas) / (width * 100_000), 3) if deltas else None
    return peaks


def manager_every_second_peaks(rows):
    widths = (5, 10, 20)
    peaks = {width: None for width in widths}
    recent = []
    for row in rows:
        seconds, ms = row["seconds"], row["managerKernelMs"]
        # A missing counter, a late tick or a partial final interval breaks a run.
        if ms is None or not 1 <= seconds <= 1.5:
            recent.clear()
            continue
        recent.append(ms / (10 * seconds))
        if len(recent) > max(widths):
            recent.pop(0)
        for width in widths:
            if len(recent) >= width:
                floor = min(recent[-width:])
                if peaks[width] is None or floor > peaks[width]:
                    peaks[width] = floor
    return {str(width): round(value, 3) if value is not None else None for width, value in peaks.items()}


def measure(pid, start, args, tick=None, grow=None):
    rows = []
    with owned(open_process(0x101000, False, pid)) as handle:  # SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION
        sampler = Sampler(pid, handle)
        sampler.sample()
        growth = 0
        growth_interval = 0.25 if args.scenario == "heavy" else 3
        next_growth = time.monotonic() + growth_interval
        while time.monotonic() < start + args.seconds:
            deadline = min(start + args.seconds, time.monotonic() + args.interval)
            while grow and next_growth < deadline:
                time.sleep(max(0, next_growth - time.monotonic()))
                growth += 1
                grow(growth)
                next_growth += growth_interval
            time.sleep(max(0, deadline - time.monotonic()))
            row = sampler.sample()
            row["at"] = round(time.monotonic() - start, 3)
            if tick:
                tick(row)
            rows.append(row)
    return dict(summary=summarize(rows, args), samples=rows)


def summarize(rows, args):
    window = [r for r in rows if r["at"] > args.warmup and r["at"] - r["seconds"] < args.seconds]
    if not window:
        raise RuntimeError("No complete sampling interval after warmup")
    # Clip the two edge intervals to the requested wall-clock window.
    overlaps = [min(args.seconds, r["at"]) - max(args.warmup, r["at"] - r["seconds"]) for r in window]
    weights = [overlap / r["seconds"] for overlap, r in zip(overlaps, window)]
    duration = sum(overlaps)
    kernel_ms = sum(weight * row["kernelMs"] for weight, row in zip(weights, window))
    user_ms = sum(weight * row["userMs"] for weight, row in zip(weights, window))
    roots = sorted({root for row in window for root in row["workersByRoot"]})
    root_ranges = {}
    for root in roots:
        counts = [row["workersByRoot"].get(root, 0) for row in window]
        root_ranges[root] = [min(counts), max(counts)]
    summary = dict(windowSeconds=round(duration, 3), samples=len(window),
                   namedRootWorkers=[min(r["namedRootWorkers"] for r in window), max(r["namedRootWorkers"] for r in window)],
                   workersByRootRange=root_ranges,
                   threads=[min(r["threads"] for r in window), max(r["threads"] for r in window)],
                   medianWorkingSetMiB=statistics.median(r["workingSetMiB"] for r in window),
                   kernelOneCorePercent=round(kernel_ms / duration / 10, 3),
                   userOneCorePercent=round(user_ms / duration / 10, 3),
                   oneCorePercent=round((kernel_ms + user_ms) / duration / 10, 3),
                   managerEverySecondPeakPercent=manager_every_second_peaks(rows),
                   managerCoverage=0)
    # A persistent manager must appear in every interval on its root. When a
    # second worker briefly shares that root, follow the persistent TID only.
    candidates = [{v["tid"]: v["kernelMs"] for v in r["managerCandidates"] if v["continuous"]} for r in window]
    persistent = set(candidates[0]).intersection(*candidates[1:])
    rates = {tid: sum(weight * sample[tid] for weight, sample in zip(weights, candidates)) / duration
             for tid in persistent}
    if len(persistent) == 1:
        tid, = persistent
        per_second = rates[tid]
        peak_percent = max(sample[tid] / row["seconds"] / 10 for sample, row in zip(candidates, window))
        summary.update(managerKernelMsPerSecond=round(per_second, 3), managerKernelOneCorePercent=round(per_second / 10, 3),
                       managerPeakKernelOneCorePercent=round(peak_percent, 3),
                       managerRoot=window[0]["managerRoot"], managerTid=tid, managerCoverage=len(window))
        # A root worker may be parked and its bucket empty at the timer tick.
        # Group observed manager time by pool size without assuming every worker was scanned.
        groups = {}
        for row, span, weight, sample in zip(window, overlaps, weights, candidates):
            group = groups.setdefault(row["namedRootWorkers"], [0.0, 0.0])
            group[0] += span
            group[1] += weight * sample[tid]
        summary["byNamedRootWorkers"] = {count: dict(seconds=round(span, 2), managerKernelMsPerSecond=round(ms / span, 3))
                                         for count, (span, ms) in sorted(groups.items())}
    elif rates:
        summary["managerCandidateOneCorePercentRange"] = [round(min(rates.values()) / 10, 3), round(max(rates.values()) / 10, 3)]
    return summary


def workload(args):
    with ExitStack() as stack:
        root = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="pacer-census-")))
        env = isolated_environment(root)
        idle = args.scenario == "idle"
        grow = None if idle else fixture(root, stack, args.scenario == "heavy")
        params = {p + "Home": str(root / p) for p in ("codex", "deepseek", "claude")}
        params.update(enabledProviders=PROVIDERS, harnessHomes={p: str(root / p) for p in ("antigravity", "workbuddy")},
                      monitorDurable=False, monitorWSL=False, monitorSSH=False, expanded=False,
                      codexExecutable=str(root / "absent.exe"), webAvailable=False)
        engine = args.engine.resolve()
        start = time.monotonic()
        proc = stack.enter_context(subprocess.Popen([str(engine), "--read-only-diagnostics"], cwd=root, env=env,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, creationflags=subprocess.CREATE_NO_WINDOW))
        hello, snapshot = threading.Event(), threading.Event()
        first_task, snapshot_times = {}, []
        errors = shutdown_replies = 0
        process_handle = stack.enter_context(owned(open_process(0x1000, False, proc.pid)))
        counters = [(0.0, 0)]  # Zero immediately before CreateProcess.
        counter_lock = threading.Lock()
        stop_sampling = threading.Event()

        def sample_counter():
            with counter_lock:
                _, kernel, _ = times(process_times, process_handle)
                at = time.monotonic() - start
                counters.append((at, kernel))
                return at

        def sample_process():
            while not stop_sampling.wait(0.25):
                sample_counter()

        def read():
            nonlocal errors, shutdown_replies
            for line in proc.stdout:
                try:
                    msg = json.loads(line)
                    kind = msg["type"]
                    if kind == "hello":
                        hello.set()
                    elif kind == "snapshot":
                        at = sample_counter() if not snapshot_times else time.monotonic() - start
                        for task in msg.get("tasks", []):
                            if task.get("provider") in PROVIDERS:
                                first_task.setdefault(task["provider"], at)
                        snapshot_times.append(at)
                        snapshot.set()
                    elif kind == "error":
                        errors += 1
                    elif kind == "result" and msg.get("id") == "shutdown" and msg.get("ok") is True:
                        shutdown_replies += 1
                except (TypeError, ValueError, KeyError):
                    errors += 1

        def send(method, **fields):
            msg = dict(protocolVersion=1, id=method, method=method, **fields)
            proc.stdin.write(json.dumps(msg).encode() + b"\n")
            proc.stdin.flush()

        reader = threading.Thread(target=read)
        counter_reader = stack.enter_context(ThreadPoolExecutor(max_workers=1)).submit(sample_process)
        stack.callback(stop_sampling.set)
        reader.start()
        try:
            if not hello.wait(15):
                raise RuntimeError("No engine hello")
            send("initialize", supportsHarnessModules=True, params=params)
            if not snapshot.wait(20):
                raise RuntimeError("No initial projection")
            if args.output:
                print("Sampling the isolated engine.", flush=True)

            def tick(row):
                if proc.poll() is not None:
                    raise RuntimeError("Engine exited during sampling")
                row["snapshots"] = len(snapshot_times)

            report = measure(proc.pid, start, args, tick, grow)
            stop_sampling.set()
            counter_reader.result()
            sample_counter()
            sent = time.monotonic()
            send("shutdown")
            proc.wait(timeout=3)
            shutdown = time.monotonic() - sent
        finally:
            stop_sampling.set()
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5)
            reader.join()
        stamps = [t for t in snapshot_times if args.warmup <= t <= args.seconds]
        boundaries = [args.warmup, *stamps, args.seconds]
        with engine.open("rb") as exe:
            digest = hashlib.file_digest(exe, "sha256").hexdigest()
        report["processKernelSamples"] = [dict(at=round(at, 6), kernelTicks=ticks) for at, ticks in counters]
        report["summary"].update(engineSha256=digest, scenario=args.scenario, firstSnapshotSeconds=round(snapshot_times[0], 4),
            processKernelPeakPercent=dict(includingStartup=rolling_kernel_peaks(counters, 0),
                                          afterFirstSnapshot=rolling_kernel_peaks(counters, snapshot_times[0])),
            maxCounterGapSeconds=round(max(b[0] - a[0] for a, b in zip(counters, counters[1:])), 3),
            firstTaskSeconds=first_task, snapshotsAfterWarmup=len(stamps),
            longestSnapshotGapSeconds=round(max(b - a for a, b in zip(boundaries, boundaries[1:])), 3),
            protocolErrors=errors, shutdownReplies=shutdown_replies, shutdownSeconds=round(shutdown, 3),
            exitCode=proc.returncode)
        return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--probe", action="store_true", help="Measure ambient WCT on this process")
    mode.add_argument("--pid", type=int, help="Query a running engine without sending commands")
    mode.add_argument("--engine", type=Path, help="Launch an offline synthetic workload (Python 3.14+)")
    parser.add_argument("--scenario", choices=("idle", "standard", "heavy"), default="standard")
    parser.add_argument("--seconds", type=int, default=660)
    parser.add_argument("--warmup", type=int, default=60)
    parser.add_argument("--interval", type=int, choices=(1, 2), default=1)
    parser.add_argument("--output", type=Path, help="Write summary and per-interval samples to JSON")
    args = parser.parse_args()
    if args.seconds <= args.warmup + args.interval or args.warmup < 0:
        parser.error("Allow at least one full interval after warmup")
    before = ambient()
    if args.probe:
        report = {"summary": before}
    else:
        report = workload(args) if args.engine else measure(args.pid, time.monotonic(), args)
        report["summary"].update(before=before, after=ambient())
    if args.output:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(report, separators=(",", ":")) + "\n", encoding="utf-8")
    print(json.dumps(report["summary"] if args.output or args.probe else report, separators=(",", ":")))
    summary = report["summary"]
    if args.engine and (summary["protocolErrors"] or summary["exitCode"] or summary["shutdownReplies"] != 1
                        or summary["shutdownSeconds"] > 1):
        sys.exit("Engine protocol or shutdown check failed")
    if args.engine and args.scenario != "idle" and set(summary["firstTaskSeconds"]) != set(PROVIDERS):
        sys.exit("Some fixture providers did not project a task")
    if args.engine and args.scenario != "idle" and args.seconds - args.warmup >= 15 and not summary["snapshotsAfterWarmup"]:
        sys.exit("No workload snapshots arrived during measurement")


if __name__ == "__main__":
    try:
        main()
    except OSError as error:
        sys.exit(f"Windows operation failed (error {getattr(error, 'winerror', None) or error.errno})")
    except (RuntimeError, subprocess.TimeoutExpired) as error:
        sys.exit(str(error) if isinstance(error, RuntimeError) else "Engine shutdown timed out")
