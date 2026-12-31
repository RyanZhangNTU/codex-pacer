#!/bin/bash
# Local OpenCode build & install without a full Xcode installation.
#
# Pulls the official Codex Pacer branch, replays this OpenCode feature branch
# on top of it in a temporary git worktree, builds the release app with the
# Command Line Tools, packages its SwiftPM resource bundle where Bundle.module
# finds it, backs up the installed app, installs and launches it.
#
# Environment overrides:
#   PACER_UPSTREAM_BRANCH          official branch to build on (default: main)
#   PACER_UPSTREAM_URL             official repository URL
#   PACER_OPENCODE_FEATURE_REF     feature branch/ref (default: codex/opencode-support)
#   PACER_OPENCODE_FEATURE_BASE    commit before the OpenCode commits
#   PACER_LOCAL_APP_DEST           install destination (default: /Applications/Codex Pacer.app)
#   PACER_LOCAL_BACKUP_ROOT        backups of the previous installed app
#   PACER_LOCAL_BUILD_ONLY=1       stop after printing the built app path
#   PACER_LOCAL_SKIP_LAUNCH=1      install without opening the app
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

UPSTREAM_URL="${PACER_UPSTREAM_URL:-https://github.com/RyanZhangNTU/codex-pacer.git}"
UPSTREAM_BRANCH="${PACER_UPSTREAM_BRANCH:-main}"
FEATURE_REF="${PACER_OPENCODE_FEATURE_REF:-codex/opencode-support}"
# Parent of the first OpenCode commit on the original PR branch. Later feature
# commits (including updates to this script) are replayed after it.
FEATURE_BASE="${PACER_OPENCODE_FEATURE_BASE:-63ec52692e424cfbf43881e550574b97aab158be}"
DEST="${PACER_LOCAL_APP_DEST:-/Applications/Codex Pacer.app}"
BACKUP_ROOT="${PACER_LOCAL_BACKUP_ROOT:-$HOME/Library/Application Support/Codex Pacer Local/backups}"

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "error: run this from a Codex Pacer git checkout" >&2
    exit 1
fi
if ! git rev-parse --verify --quiet "$FEATURE_REF^{commit}" >/dev/null; then
    echo "error: OpenCode feature ref '$FEATURE_REF' not found" >&2
    exit 1
fi
if ! git cat-file -e "$FEATURE_BASE^{commit}" 2>/dev/null; then
    echo "error: feature base commit '$FEATURE_BASE' not found" >&2
    exit 1
fi

echo "==> Fetching official $UPSTREAM_BRANCH"
git fetch --no-tags --quiet "$UPSTREAM_URL" "refs/heads/$UPSTREAM_BRANCH:refs/pacer-local/upstream-$UPSTREAM_BRANCH"
UPSTREAM_REF="refs/pacer-local/upstream-$UPSTREAM_BRANCH"

# git cherry compares patch ids: '-' means the patch is already present in the
# official branch (for example after the PR is merged), '+' means replay it.
COMMITS=()
while IFS= read -r line; do
    [ "${line:0:1}" = "+" ] || continue
    COMMITS+=("${line:2}")
done < <(git cherry "$UPSTREAM_REF" "$FEATURE_REF" "$FEATURE_BASE")
if [ "${#COMMITS[@]}" -eq 0 ]; then
    echo "==> Official $UPSTREAM_BRANCH already contains the OpenCode patches"
else
    echo "==> Replaying ${#COMMITS[@]} OpenCode commit(s) on official $UPSTREAM_BRANCH"
fi

WORKTREE="$(mktemp -d "${TMPDIR:-/tmp}/pacer-opencode-local.XXXXXX")"
rmdir "$WORKTREE"
LOG="$(mktemp "${TMPDIR:-/tmp}/pacer-opencode-build.XXXXXX.log")"
KEEP_WORKTREE=0
cleanup() {
    rm -f "$LOG"
    if [ "$KEEP_WORKTREE" = 0 ]; then
        git worktree remove --force "$WORKTREE" >/dev/null 2>&1 || true
        rm -rf "$WORKTREE"
    fi
}
trap cleanup EXIT

git worktree add --quiet --detach "$WORKTREE" "$UPSTREAM_REF"
if [ "${#COMMITS[@]}" -gt 0 ]; then
    if ! git -C "$WORKTREE" cherry-pick "${COMMITS[@]}" >/dev/null 2>&1; then
        echo "error: OpenCode commits do not apply cleanly on official $UPSTREAM_BRANCH." >&2
        echo "       Resolve the conflict in: $WORKTREE" >&2
        KEEP_WORKTREE=1
        exit 2
    fi
fi
if grep -R --include='*.swift' -n '@Entry' "$WORKTREE/native/Sources/PacerIsland" >/dev/null 2>&1; then
    echo "error: upstream added @Entry macros that need explicit EnvironmentKey replacements for CLT-only builds." >&2
    echo "       Worktree kept at: $WORKTREE" >&2
    KEEP_WORKTREE=1
    exit 3
fi

echo "==> Building release with Command Line Tools (make build)"
if ! (cd "$WORKTREE" && make build) >"$LOG" 2>&1; then
    echo "error: release build failed; last log lines:" >&2
    tail -n 40 "$LOG" >&2 || true
    exit 1
fi
APP="$(awk '/^App: /{sub(/^App: /, ""); print; exit}' "$LOG")"
if [ ! -d "$APP" ]; then
    echo "error: build succeeded but did not report an app bundle" >&2
    exit 1
fi
RESOURCE_BUNDLE="$APP/Contents/Resources/CodexPacerIsland_PacerCore.bundle"
if [ ! -d "$RESOURCE_BUNDLE" ]; then
    echo "error: built app is missing its Core resource bundle" >&2
    exit 1
fi

# SwiftPM's generated Bundle.module accessor looks next to Bundle.main.bundleURL
# (the .app root), while the release script copies the bundle into Contents/Resources.
# Keep both for this local ad-hoc build; no full Xcode installation is required.
ditto --norsrc --noextattr "$RESOURCE_BUNDLE" "$APP/CodexPacerIsland_PacerCore.bundle"
# codesign exits 1 with "unsealed contents present in the bundle root" for this
# local-only resource placement, but still writes a usable ad-hoc signature.
codesign --force --sign - "$APP" >/dev/null 2>&1 || true
if ! codesign -dv "$APP" >/dev/null 2>&1; then
    echo "error: ad-hoc signing the local app failed" >&2
    exit 1
fi
if [ "${PACER_LOCAL_BUILD_ONLY:-0}" = 1 ]; then
    echo "App: $APP"
    KEEP_WORKTREE=1
    trap - EXIT
    rm -f "$LOG"
    echo "Worktree kept at: $WORKTREE"
    exit 0
fi

echo "==> Backing up and installing to $DEST"
osascript -e 'tell application id "com.codexpacer.app" to quit' >/dev/null 2>&1 || true
for _ in $(seq 1 20); do
    pgrep -f "$DEST/Contents/MacOS/CodexPacerIsland" >/dev/null 2>&1 || break
    sleep 0.5
done
if pgrep -f "$DEST/Contents/MacOS/CodexPacerIsland" >/dev/null 2>&1; then
    pkill -f "$DEST/Contents/MacOS/CodexPacerIsland" >/dev/null 2>&1 || true
    sleep 1
fi
if [ -d "$DEST" ]; then
    mkdir -p "$BACKUP_ROOT"
    BACKUP="$BACKUP_ROOT/Codex Pacer $(date +%Y%m%d-%H%M%S).app"
    ditto "$DEST" "$BACKUP"
    echo "Backup: $BACKUP"
fi
rm -rf "$DEST"
ditto "$APP" "$DEST"
if [ "${PACER_LOCAL_SKIP_LAUNCH:-0}" != 1 ]; then
    open -a "$DEST"
    sleep 2
fi
echo "Installed: $DEST"
pgrep -lf "$DEST/Contents/MacOS/CodexPacerIsland" | cut -c1-160 || true
