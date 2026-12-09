"""Build from a source snapshot outside OneDrive and the working tree."""
from hashlib import sha256
from pathlib import Path
import json
import os
import re
import shutil
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
# Other worktrees and recent commits reuse recent snapshots; older ones are staged again when needed.
KEPT_SNAPSHOTS = 6
SNAPSHOT_RETENTION = 3 * 24 * 3600
DIRECTORIES = (
    "native/Sources/PacerCore", "native/Sources/CZstd", "native/Sources/CGzip", "native/Tests/PacerCoreTests", "native/Tests/PresentationTables",
    "windows/Engine", "windows/EngineSupport", "windows/Native", "windows/Tests/EngineTests",
    "windows/Bridge", "windows/InstallerSupport", "windows/InstallerHooks",
)


def stage():
    sources = [ROOT / "Package.swift", ROOT / "native/Info.plist"]
    if (ROOT / "Package.resolved").is_file():
        sources.append(ROOT / "Package.resolved")
    for name in DIRECTORIES:
        sources.extend(path for path in (ROOT / name).rglob("*") if path.is_file())
    digest = sha256()
    entries = []
    for path in sorted(sources):
        relative = path.relative_to(ROOT).as_posix()
        data = path.read_bytes()
        digest.update(relative.encode() + b"\0" + sha256(data).digest())
        entries.append((relative, data))
    fingerprint = digest.hexdigest()
    # environment.ps1 points TEMP at a folder of its own and keeps the user's TEMP here.
    directory = Path(os.environ.get("PACER_SYSTEM_TEMP") or tempfile.gettempdir()) / "codex-pacer-windows" / fingerprint[:24]
    directory.mkdir(parents=True, exist_ok=True)
    for relative, data in entries:
        target = directory / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        if target.is_symlink():
            raise RuntimeError("Source snapshot contains an unexpected symbolic link")
        if not target.exists() or target.read_bytes() != data:
            target.write_bytes(data)
    (directory / "source-receipt.json").write_text(json.dumps({
        "sha256": fingerprint,
        "files": {name: sha256(data).hexdigest() for name, data in entries},
    }, indent=2) + "\n", encoding="utf-8")
    prune(directory)
    return directory


def prune(current):
    """Removes snapshots beyond the most recently staged ones once they are a few days old.

    Staging rewrites the receipt, so its time is when the snapshot was last used. The shared
    build caches beside the snapshots (build-*) are never touched."""
    def used(path):
        receipt = path / "source-receipt.json"
        try:
            return (receipt if receipt.is_file() else path).stat().st_mtime
        except OSError:
            return 0

    snapshots = [path for path in current.parent.iterdir()
                 if path != current and re.fullmatch(r"[0-9a-f]{24}", path.name) and path.is_dir()
                 and not path.is_symlink() and not getattr(path, "is_junction", lambda: False)()]
    cutoff = time.time() - SNAPSHOT_RETENTION
    for path in sorted(snapshots, key=used, reverse=True)[KEPT_SNAPSHOTS - 1:]:
        if used(path) < cutoff:
            shutil.rmtree(path, ignore_errors=True)


if __name__ == "__main__":
    print(stage())
