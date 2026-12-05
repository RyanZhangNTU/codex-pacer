#!/bin/bash
set -euo pipefail
task_root="$(cd "$(dirname "$0")/../.." && pwd)"
source "$task_root/scripts/native/temp-cleanup.sh"
pacer_prune_workspaces
task_build="$(mktemp -d "$pacer_temp_root/codex-pacer-build.XXXXXX")"
task_external_app=${1:-}
cleanup_build() {
    local status=$?
    if (( status != 0 )) && [[ ${PACER_KEEP_BUILD_DIR:-0} == 1 ]]; then
        printf 'Build directory: %s\n' "$task_build" >&2
    elif (( status != 0 )) || [[ -n "$task_external_app" ]]; then
        rm -rf -- "$task_build"
    fi
}
trap cleanup_build EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
pacer_lock_workspace
# Only a verified app at the workspace root counts towards retention.
task_app="${task_external_app:-$task_build/stage/Codex Pacer.app}"
task_identity="${2:--}"
mkdir -p "$task_build/native" "$task_app/Contents/MacOS" "$task_app/Contents/Resources" "$task_app/Contents/Frameworks"
source "$task_root/scripts/native/swiftpm-environment.sh"
rsync -a --exclude=.build --exclude=.swiftpm "$task_root/native/" "$task_build/native/"
task_flags=("${task_swift_flags[@]}" -c release)
if [[ "${PACER_UNIVERSAL:-0}" == 1 ]]; then task_flags+=(--arch arm64 --arch x86_64); fi
swift build "${task_flags[@]}"
task_bin="$(swift build "${task_flags[@]}" --show-bin-path)"
cp -X "$task_bin/CodexPacerIsland" "$task_app/Contents/MacOS/CodexPacerIsland"
cp -X "$task_bin/PacerRelaunch" "$task_app/Contents/MacOS/PacerRelaunch"
ditto --norsrc --noextattr "$task_bin/CodexPacerIsland_PacerCore.bundle" "$task_app/Contents/Resources/CodexPacerIsland_PacerCore.bundle"
cp -X "$task_root/native/Resources/Pacer.icns" "$task_app/Contents/Resources/Pacer.icns"
cp -X "$task_root/native/Resources/Sparkle-LICENSE.txt" "$task_app/Contents/Resources/Sparkle-LICENSE.txt"
cp -X "$task_root/native/Sources/CZstd/LICENSE" "$task_app/Contents/Resources/Zstandard-LICENSE.txt"
cp -X "$task_root/native/Info.plist" "$task_app/Contents/Info.plist"
if [[ "${PACER_UNIVERSAL:-0}" == 1 ]]; then
    for task_executable in CodexPacerIsland PacerRelaunch; do
        task_architectures=" $(lipo -archs "$task_app/Contents/MacOS/$task_executable") "
        for task_arch in arm64 x86_64; do
            [[ "$task_architectures" == *" $task_arch "* ]] || { echo "Missing $task_executable architecture: $task_arch" >&2; exit 1; }
        done
    done
fi
task_resources="$task_app/Contents/Resources/CodexPacerIsland_PacerCore.bundle"
if [[ -d "$task_resources/Contents/Resources" ]]; then
    task_resources="$task_resources/Contents/Resources"
fi
for task_language in en zh-Hans; do
    [[ -f "$task_resources/$task_language.lproj/Localizable.strings" ]] \
        || { echo "Missing localization: $task_language" >&2; exit 1; }
done
python3 "$task_root/scripts/native/embed-sparkle.py" "$task_build/.build/artifacts" "$task_app" "$task_identity"
if [[ "$task_identity" == - ]]; then
    codesign --force --sign - "$task_app/Contents/MacOS/PacerRelaunch"
    codesign --force --sign - "$task_app"
else
    codesign --force --sign "$task_identity" --options runtime --timestamp "$task_app/Contents/MacOS/PacerRelaunch"
    codesign --force --sign "$task_identity" --options runtime --timestamp "$task_app"
fi
codesign --verify --deep --strict "$task_app"
if [[ -n "${3:-}" ]]; then
    ditto "$task_build/.build/artifacts/sparkle/Sparkle/bin" "$3"
fi
if [[ -z "$task_external_app" ]]; then
    mv "$task_app" "$task_build/"
    task_app="$task_build/Codex Pacer.app"
    find "$task_build" -mindepth 1 -maxdepth 1 ! -name 'Codex Pacer.app' -exec rm -rf -- {} +
    printf 'Build directory: %s\n' "$task_build"
fi
printf 'App: %s\n' "$task_app"
