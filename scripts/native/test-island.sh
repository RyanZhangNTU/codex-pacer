#!/bin/bash
set -euo pipefail
task_root="$(cd "$(dirname "$0")/../.." && pwd)"
source "$task_root/scripts/native/temp-cleanup.sh"
pacer_prune_workspaces
task_build="$(mktemp -d "$pacer_temp_root/codex-pacer-island-test.XXXXXX")"
cleanup_test() {
    local status=$?
    set +e
    if [[ ${PACER_KEEP_TEST_DIR:-0} == 1 ]]; then
        printf 'Test directory: %s\n' "$task_build"
    else
        rm -rf -- "$task_build"
    fi
    exit "$status"
}
trap cleanup_test EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
pacer_lock_workspace
mkdir -p "$task_build/native"
source "$task_root/scripts/native/swiftpm-environment.sh"
rsync -a --exclude=.build --exclude=.swiftpm "$task_root/native/" "$task_build/native/"
if [[ -n "${TEST_FILTER:-}" ]]; then task_swift_flags+=(--filter "$TEST_FILTER"); fi
swift test "${task_swift_flags[@]}"
