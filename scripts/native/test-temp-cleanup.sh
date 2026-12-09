#!/bin/bash
set -euo pipefail
PACER_TEMP_ROOT=$(mktemp -d "${TMPDIR:-/private/tmp}/pacer-prune-test.XXXXXX")
trap 'rm -rf -- "$PACER_TEMP_ROOT"' EXIT
source "$(dirname "$0")/temp-cleanup.sh"
cd "$PACER_TEMP_ROOT"

age_hours() { touch -t "$(date -v-"${1}"H +%Y%m%d%H%M.%S)" "$2"; }
test_dir=codex-pacer-island-test
build_dir=codex-pacer-build
mkdir "$test_dir.old001" "$test_dir.new001" "$test_dir.active"
mkdir unrelated "$test_dir.toolong" codex-pacer-swiftpm-123
touch unrelated/sentinel "$build_dir.file01"
ln -s "$PACER_TEMP_ROOT/unrelated" "$test_dir.link01"
touch -h -t "$(date -v-7H +%Y%m%d%H%M.%S)" "$test_dir.link01"
ln -s "$PACER_TEMP_ROOT/unrelated" "$test_dir.old001/nested"
for dir in "$test_dir.old001" "$test_dir.active" unrelated "$test_dir.toolong" codex-pacer-swiftpm-123 "$build_dir.file01"; do
    age_hours 7 "$dir"
done
task_build="$PACER_TEMP_ROOT/$test_dir.active"
pacer_lock_workspace

for number in 1 2 3 4; do
    mkdir -p "$build_dir.00000$number/Codex Pacer.app"
    age_hours "$((144 - number * 24))" "$build_dir.00000$number"
done
mkdir "$build_dir.noapps"
ln -s "$PACER_TEMP_ROOT/unrelated" "$build_dir.noapps/Codex Pacer.app"
age_hours 49 "$build_dir.noapps"
pacer_prune_workspaces
[[ ! -e "$test_dir.old001" && -d "$test_dir.new001" && -d "$test_dir.active" ]]
echo 'PASS old test removed, fresh and locked tests kept'
[[ ! -e "$build_dir.000001" && ! -e "$build_dir.noapps" ]]
for number in 2 3 4; do [[ -d "$build_dir.00000$number/Codex Pacer.app" ]]; done
echo 'PASS three newest apps kept, older build and abandoned workspace removed'
[[ -d "$test_dir.toolong" && -d codex-pacer-swiftpm-123 && -f "$build_dir.file01" ]]
[[ -L "$test_dir.link01" && -f unrelated/sentinel ]]
echo 'PASS unrelated names, cache, regular file, symlink and its target kept'

for number in 2 3 4; do touch "$build_dir.00000$number"; done
mkdir -p "$build_dir.000005/Codex Pacer.app"
age_hours 47 "$build_dir.000005"
[[ -z "$(pacer_prune_workspaces 2>&1)" && -d "$build_dir.000005" ]]
echo 'PASS fourth app under two days kept, quiet when nothing removed'
exec 9<&-
pacer_prune_workspaces
[[ ! -e "$test_dir.active" ]]
echo 'PASS stale test removed after lock release'
