#!/usr/bin/env bash
# Helpers for tests that press keys through pty_driver.py.
#
# Usage: source this file. It needs nothing else.

PTY_FIXTURES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PTY_DRIVER="${PTY_FIXTURES_DIR}/pty_driver.py"

# Echoes the state letter of a process ('R', 'S', 'T' for stopped, 'Z' for a
# zombie, ...), or '-' when there is no such process.
function proc_state() {
    local pid="$1" text=""
    [[ -n "$pid" ]] || { echo "-"; return 0; }
    { read -r -d '' text < "/proc/${pid}/stat"; } 2> /dev/null || true
    if [[ "$text" != *") "* ]]; then
        echo "-"
        return 0
    fi
    text="${text##*) }"
    echo "${text%% *}"
}

# Echoes the PID stored in a file, or nothing.
function pid_in() {
    local pid=""
    [[ -s "$1" ]] && read -r pid < "$1"
    echo "${pid:-}"
}

# Succeeds once none of the processes named by the given PID files is running.
# Waits up to three seconds for that. A missing PID file counts as "not
# running", so check first that the stand-in did start.
function all_gone() {
    local file state tries=0 busy
    while true; do
        busy=""
        for file in "$@"; do
            state=$(proc_state "$(pid_in "$file")")
            if [[ "$state" != "-" && "$state" != "Z" ]]; then
                busy+="$(basename "$file")=${state} "
            fi
        done
        [[ -z "$busy" ]] && return 0
        if (( tries >= 30 )); then
            echo "still running: ${busy}" >&2
            return 1
        fi
        sleep 0.1
        tries=$(( tries + 1 ))
    done
}

# Kills the processes named by the given PID files, and their process groups.
# For cleaning up after a test, whatever state it ended in.
function kill_recorded() {
    local file pid
    for file in "$@"; do
        pid=$(pid_in "$file")
        [[ -n "$pid" ]] || continue
        kill -KILL -- "-${pid}" 2> /dev/null
        kill -KILL "$pid" 2> /dev/null
    done
    return 0
}
