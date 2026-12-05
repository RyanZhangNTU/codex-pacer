# shellcheck shell=bash
# Sourced by the Mac build and test scripts. Tests can isolate their temp root.
pacer_temp_root=${PACER_TEMP_ROOT:-/private/tmp}

pacer_lock_workspace() {
    # The shell holds the directory lock until exit, even for runs older than
    # the pruning cutoff. The kernel releases it if the process is killed.
    exec 9<"$task_build"
    lockf 9
}

pacer_workspaces_newest_first() {
    local dir mtime
    for dir in "$pacer_temp_root"/codex-pacer-{build,island-test}.??????; do
        [[ ! -L "$dir" && -d "$dir" && -O "$dir" ]] || continue
        mtime=$(stat -f '%.9Fm' "$dir" 2>/dev/null) || continue
        printf '%s %s\0' "$mtime" "$dir"
    done | LC_ALL=C sort -zrn
}

pacer_prune_workspaces() (
    local now entry dir mtime max_age apps=0
    now=$(date +%s)
    while IFS= read -r -d '' entry; do
        dir=${entry#* }
        [[ ! -L "$dir" && -d "$dir" && -O "$dir" ]] || continue
        { exec 8<"$dir"; } 2>/dev/null || continue
        lockf -s -t 0 8 || continue
        # A run may have finished since the listing. Check its age under lock.
        mtime=$(stat -f %m "$dir" 2>/dev/null) || continue
        case ${dir##*/} in
            codex-pacer-island-test.*) max_age=$((6 * 60 * 60)) ;;
            codex-pacer-build.*)
                max_age=$((2 * 24 * 60 * 60))
                if [[ ! -L "$dir/Codex Pacer.app" && -d "$dir/Codex Pacer.app" ]]; then
                    apps=$((apps + 1))
                    (( apps > 3 )) || continue
                fi
                ;;
        esac
        (( now - mtime > max_age )) || continue
        rm -rf -- "$dir"
        printf 'Pruned %s\n' "$dir" >&2
    done < <(pacer_workspaces_newest_first)
)
