#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0
#
# A script to run ATest against a matrix of device builds (Cuttlefish or physical device).
# It parses the provided e2e_matrix.json, provisions the devices, runs ATest, and
# collects the generated logs into a structured report folder.

set -euo pipefail

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"
TOOLS_DIR="$( dirname "$SCRIPT_DIR" )"

# --- Scripts ---
readonly LAUNCH_CVD_SCRIPT="${TOOLS_DIR}/launch_cvd.sh"
readonly FLASH_DEVICE_SCRIPT="${TOOLS_DIR}/flash_device.sh"
readonly RUN_TEST_SCRIPT="${TOOLS_DIR}/run_test_only.sh"

LIB_PATH="${TOOLS_DIR}/common_lib.sh"
if [[ -f "$LIB_PATH" ]]; then
    if ! source "$LIB_PATH"; then
        echo "Fatal Error: Cannot load library '$LIB_PATH'" >&2
        exit 1
    fi
else
    echo "Fatal Error: Cannot find library '$LIB_PATH'" >&2
    exit 1
fi

DEVICE_UTIL_PATH="${TOOLS_DIR}/lib/device_util.sh"
if [[ -f "$DEVICE_UTIL_PATH" ]]; then
    if ! source "$DEVICE_UTIL_PATH"; then
        echo "Fatal Error: Cannot load library '$DEVICE_UTIL_PATH'" >&2
        exit 1
    fi
else
    echo "Fatal Error: Cannot find library '$DEVICE_UTIL_PATH'" >&2
    exit 1
fi

WORKSPACE_DIR="$( dirname "$TOOLS_DIR" )"
RUN_ID=$(date +%Y%m%d_%H%M%S)

# Default Options
JSON_FILE=""
OUT_DIR="${SCRIPT_DIR}/out"
REPORTS_DIR="${SCRIPT_DIR}/reports"
DRY_RUN=false
KEEP_DEVICE=false
FAIL_FAST=false
FAIL_FAST_ABORTED=false
REUSE_DEVICE=false
RESUME=false
RESUME_FROM=""
SKIP_INITIAL_FLASH=false
DEVICE_STATE_FILE="${OUT_DIR}/.matrix_active_devices"
JOB_FILTER=""
TEST_SUITE_OVERRIDE=""
SERIAL_OVERRIDE=""

# Trap for cleaning up temporary files on exit/interrupt
CVD_SERIAL_FILE=""
ATEST_LOG_FILE=""
# Written by launch_cvd.sh. Names the instance acloud created, which is how
# teardown knows what to delete when the launch did not return a serial.
CVD_REPORT_FILE=""
# Instances that already existed when the current job started launching, and
# whether that snapshot was actually taken. An empty snapshot from a job that
# never launched would make every running instance look new.
INSTANCES_BEFORE_LAUNCH=""
LAUNCH_ATTEMPTED=false
# Instances left running because of --keep-device, reported at the end.
KEPT_INSTANCES=()

# --- Stopping, pausing and aborting a run -----------------------------------
#
# Everything the signal handlers read gets a value here, before the traps are
# set. Under 'set -u' a handler that reads an unset variable ends the script on
# the spot, with status 1 and a shell error instead of a cleanup.
readonly ORIGINAL_ARGS=("$@")
USER_RUN_ID=""
STATE_FILE=""
declare -A JOB_STATUS_MAP=()
declare -i TOTAL_SUCCESS=0
declare -i TOTAL_COMPLETED_WITH_FAILURES=0
declare -i TOTAL_ERROR=0
JOB_ID=""
DEVICE_TYPE=""
SERIAL=""
PB_BUILD_ID=""
TEST_TIMEOUT=""
# True once the reports directory of this run exists. Before that nothing has
# been started, and an interrupted run leaves no files behind.
RUN_READY=false
# The job being worked on (empty between jobs), what the runner is doing for
# it, and the last job whose result went into the state file.
CURRENT_JOB_ID=""
CURRENT_STAGE=""
LAST_RECORDED_JOB=""
# False while the current job may still own a virtual device.
JOB_TEARDOWN_DONE=true
# The signal that interrupted the run, the exit code that goes with it, and
# what the runner was doing at that moment.
INTERRUPT_SIG=""
INTERRUPT_CODE=0
INTERRUPT_STAGE=""
INTERRUPT_JOB=""
# True from the moment the run is being wound down after a signal.
CLEANING=false
# True while a device deletion is running that Ctrl+C may skip, and when the
# user was last told so. See cleanup_signal_counts().
DELETION_RUNNING=false
CLEANUP_STARTED_MS=0
LAST_IGNORED_NOTE_MS=0
# True once the output of a device deletion has gone into interrupt.log.
DELETION_LOGGED=false
# Where the messages printed after a signal are also kept.
INTERRUPT_LOG=""
# A command that run_shielded() is waiting for, and where its output goes.
SHIELD_PID=""
SHIELD_OUTPUT=""
# Set by on_interrupt(), so that a 'wait' it interrupted is repeated.
WAIT_WOKEN=false
# The tee that copies the test stage's output, and the named pipes.
TEE_PID=""
ATEST_PIPE_DIR=""
CLEANUP_PIPE_DIR=""
# For this long after the device cleanup has started, Ctrl+C does not skip it.
# People press Ctrl+C several times when a program does not stop at once, and
# a skipped cleanup leaves a cloud instance running.
CLEANUP_GUARD_MS="${CLEANUP_GUARD_MS:-2000}"

# The templates in configs/ are the only copy of the example matrices. The
# README and --generate-config both point at them instead of carrying their own.
readonly CONFIG_TEMPLATE_DIR="${SCRIPT_DIR}/configs"

function generate_config_template() {
    local kind="${1:-virtual}"
    case "$kind" in
        virtual|physical) ;;
        *) abort "Unknown template '$kind'. Use 'virtual' or 'physical'." ;;
    esac
    local template="${CONFIG_TEMPLATE_DIR}/ltp_${kind}.template.json"
    if [[ ! -f "$template" ]]; then
        abort "Template not found: $template"
    fi
    cat "$template"
}

function print_help() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Run ATest against a matrix of device builds specified in a JSON file."
    echo ""
    echo "Options:"
    echo "  --generate-config [virtual|physical]"
    echo "                             Print a template JSON configuration to stdout and exit (default: virtual)"
    echo "  -c, --config <file>        Path to the JSON configuration file"
    echo "  -od, --output-dir <dir>    Directory to save reports (default: reports)"
    echo "  -j, --job-id <job_id>      Only run a specific job_id from the JSON config"
    echo "  -t, --test <test_suite>    Override the test suite specified in the JSON config"
    echo "  -s, --serial-number <sn>   Override or provide the serial number for physical devices"
    echo "  --dry-run                  Parse config and print jobs without actually launching devices or running tests"
    echo "  --keep-device, --no-teardown Do not delete virtual devices after tests complete or fail"
    echo "  --reuse-device             Reuse an existing virtual device if one was previously kept alive (implies --keep-device)"
    echo "  --fail-fast                Abort the entire matrix run if any job fails (by default, it keeps going)"
    echo ""
    echo "Stateful Resume Options:"
    echo "  --resume                   Automatically resume the matrix from the last interrupted or failed job."
    echo "                             This will reuse the same RUN_ID (so logs are grouped together) and"
    echo "                             skip jobs that are already marked as PASSED."
    echo "  --resume-from <job_id>     Skip all jobs before <job_id> and start execution from <job_id>."
    echo "                             If no --run-id is provided, it automatically loads the latest RUN_ID."
    echo "  --run-id <id>              Manually specify a RUN_ID (e.g., 20260905_123456) for logs and reports."
    echo "                             Usually combined with --resume-from."
    echo "  --skip-initial-flash       Skip the 'flash_device.sh' step ONLY for the first executed physical device job."
    echo "                             Useful when resuming a job on a device that is already fully flashed,"
    echo "                             preventing the need to wait for reflashing."
    echo ""
    echo "  -h, --help                 Display this help message"
}

function abort() {
    local message="$1"
    local exit_code="${2:-1}"
    # log_error returns non-zero; swallow it so 'set -e' does not pre-empt the
    # explicit exit below and clobber the intended exit code.
    log_error "$message" "$exit_code" 2 || true
    exit "$exit_code"
}

# Records a job failure without aborting the matrix run. Frame offset 2 makes
# the log point at the real call site instead of this wrapper.
function fail_job() {
    log_error "$1" "${2:-}" 2 || true
    JOB_FAILED=true
}

function cleanup_temp_files() {
    [[ -n "${CVD_SERIAL_FILE:-}" && -f "$CVD_SERIAL_FILE" ]] && rm -f "$CVD_SERIAL_FILE"
    [[ -n "${CVD_REPORT_FILE:-}" && -f "$CVD_REPORT_FILE" ]] && rm -f "$CVD_REPORT_FILE"
    [[ -n "${ATEST_LOG_FILE:-}" && -f "$ATEST_LOG_FILE" ]] && rm -f "$ATEST_LOG_FILE"
    # A tee that has ended cannot be killed. Without '|| true' that would end
    # this function under 'set -e', before the two directories are removed.
    [[ -n "${TEE_PID:-}" ]] && kill -KILL "$TEE_PID" 2> /dev/null || true
    [[ -n "${ATEST_PIPE_DIR:-}" && -d "$ATEST_PIPE_DIR" ]] && rm -rf "$ATEST_PIPE_DIR"
    [[ -n "${CLEANUP_PIPE_DIR:-}" && -d "$CLEANUP_PIPE_DIR" ]] && rm -rf "$CLEANUP_PIPE_DIR"
    return 0
}

# --- Cuttlefish cleanup ------------------------------------------------------
#
# 'acloud delete --all' is never used here. It removes every Cuttlefish device
# the user owns, including ones started by hand that have nothing to do with
# this run. The instances belonging to the current job are identified first,
# and when that is not possible nothing is deleted.

# Echoes the acloud binary to use, or nothing if it cannot be found.
function acloud_bin() {
    if command -v acloud > /dev/null 2>&1; then
        printf 'acloud'
        return 0
    fi
    local prebuilt="${WORKSPACE_DIR}/../../prebuilts/asuite/acloud/linux-x86/acloud"
    if [[ -x "$prebuilt" ]]; then
        printf '%s' "$prebuilt"
        return 0
    fi
    return 1
}

# Echoes the remote instance names acloud currently knows about, sorted, one
# per line.
#
# 'acloud list' accepts --report-file but never writes it, so there is no
# machine readable form and the name has to be read out of the parentheses:
#   [1]device serial: 127.0.0.1:6520 cvd-1 (ins-abc-123-target) elapsed time: ...
function acloud_instance_names() {
    local bin
    bin=$(acloud_bin) || return 0
    run_with_timeout "$DEFAULT_ACLOUD_QUERY_TIMEOUT" "$bin" list 2> /dev/null \
        | sed -n 's/.*(\(ins-[^)]*\)).*/\1/p' | sort -u || true
}

# Echoes the instance names recorded in an acloud report file.
#
# acloud writes the report once 'create' returns, so this works for a clean
# failure such as acloud stopping on its own, but not for a process that was
# killed from the outside.
function report_instance_names() {
    local report="${1:-}"
    [[ -n "$report" && -s "$report" ]] || return 0
    jq -r '((.data.devices // []) + (.data.devices_failing_boot // []))[]
           | .instance_name // empty' "$report" 2> /dev/null \
        | grep -v '^[[:space:]]*$' | sort -u || true
}

# Echoes the instance that appeared while this job was launching and that
# carries this job's build id. Last resort, for when the launch was killed and
# no report was ever written.
#
# Both conditions are required. "New since the launch started" on its own would
# also match a device the user happened to start in another terminal.
function new_instance_names() {
    local before="${1:-}" build_id="${2:-}"
    # Without a snapshot there is no "before" to compare against, so everything
    # would look new. That happens when the job reused an existing device.
    if [[ "$LAUNCH_ATTEMPTED" != "true" ]]; then
        return 0
    fi
    # 'latest' is resolved by acloud, so the real id never reaches this script
    # and there is nothing safe to match on.
    if [[ -z "$build_id" || "$build_id" == "latest" ]]; then
        return 0
    fi
    local after
    after=$(acloud_instance_names)
    local -a candidates=()
    # acloud names remote instances 'ins-{uuid}-{build_id}-{build_target}'.
    # That pattern is configurable, so no match simply means no candidates.
    mapfile -t candidates < <(
        comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after") \
            | grep -F -- "-${build_id}-" || true
    )
    # A launch creates exactly one instance. Seeing several means somebody else
    # started a device with the same build id while this job was launching, and
    # there is no way to tell which one is ours. Guessing here once deleted a
    # device somebody was still using, so say nothing instead.
    if (( ${#candidates[@]} != 1 )); then
        if (( ${#candidates[@]} > 1 )); then
            log_warn "Several devices with build id ${build_id} appeared while job ${JOB_ID} was launching: ${candidates[*]}"
            log_warn "Cannot tell which one belongs to this job, so none of them will be touched."
        fi
        return 0
    fi
    printf '%s\n' "${candidates[0]}"
}

# Deletes the Cuttlefish instances created by the job that just finished.
#
# Three ways to identify them are tried, most reliable first. If none of them
# produces a target, nothing is deleted and the user is told how to clean up.
function teardown_virtual_device() {
    local -a delete_args=()
    local -a names=()

    # 1. The launch succeeded, so the adb port identifies the device exactly.
    if [[ -n "${SERIAL:-}" ]]; then
        local adb_port="${SERIAL##*:}"
        if [[ "$adb_port" =~ ^[0-9]+$ ]]; then
            delete_args=("--adb-port" "$adb_port")
            log_info "Deleting virtual device with adb port $adb_port."
        else
            log_warn "Cannot read an adb port from serial '$SERIAL'."
        fi
    fi

    # 2. acloud stopped on its own and left a report naming the instance.
    if (( ${#delete_args[@]} == 0 )); then
        mapfile -t names < <(report_instance_names "${CVD_REPORT_FILE:-}")
        if (( ${#names[@]} > 0 )); then
            delete_args=("--instance-names" "${names[@]}")
            log_info "Deleting instance(s) named in the acloud report: ${names[*]}"
        fi
    fi

    # 3. No report, so fall back to what appeared during this launch.
    if (( ${#delete_args[@]} == 0 )); then
        mapfile -t names < <(new_instance_names "$INSTANCES_BEFORE_LAUNCH" "${PB_BUILD_ID:-}")
        if (( ${#names[@]} > 0 )); then
            delete_args=("--instance-names" "${names[@]}")
            log_warn "No acloud report available. Deleting instance(s) that appeared during this launch: ${names[*]}"
        fi
    fi

    if (( ${#delete_args[@]} == 0 )); then
        log_warn "Could not work out which virtual device belongs to job ${JOB_ID}, so nothing was deleted."
        log_warn "Check 'acloud list' and remove leftovers with 'acloud delete --instance-names <name>'."
        return 0
    fi

    local bin
    if ! bin=$(acloud_bin); then
        log_warn "Could not find the acloud binary, so the virtual device was not deleted."
        return 0
    fi

    log_info "Tearing down virtual device..."
    # acloud raises an uncaught exception when an instance has already gone
    # away, so a non-zero status here is normal and must not stop the run.
    run_with_timeout "$DEFAULT_ACLOUD_DELETE_TIMEOUT" "$bin" delete "${delete_args[@]}" \
        || log_warn "acloud delete did not finish cleanly. Check 'acloud list' for leftovers."
    return 0
}

# Remembers the instances this job left running, so the summary can name them
# instead of telling the user to delete everything.
function record_kept_instances() {
    local -a names=()
    mapfile -t names < <(report_instance_names "${CVD_REPORT_FILE:-}")
    if (( ${#names[@]} == 0 )); then
        mapfile -t names < <(new_instance_names "$INSTANCES_BEFORE_LAUNCH" "${PB_BUILD_ID:-}")
    fi
    if (( ${#names[@]} > 0 )); then
        KEPT_INSTANCES+=("${names[@]}")
    fi
    return 0
}

# --- Stopping, pausing and aborting a run -----------------------------------
#
# What each key does is described in README.md, "Stopping or pausing a run".
# Two rules shape the code below.
#
#   * The user is told. Every reaction to a key prints what is happening and
#     what can be done next. Nothing here assumes the user knows.
#   * A key must not hurt the cleanup. The terminal sends Ctrl+C to every
#     process in the foreground, so a key press this script decides to ignore
#     would still kill the 'sed', 'sort' and 'jq' that work out which device
#     to delete. The device cleanup therefore runs through run_shielded().

# The name of a signal the way a user knows it.
function signal_label() {
    case "$1" in
        INT)  printf 'Ctrl+C' ;;
        QUIT) printf 'Ctrl+\\' ;;
        TSTP) printf 'Ctrl+Z' ;;
        HUP)  printf 'SIGHUP (the terminal was closed)' ;;
        *)    printf 'SIG%s' "$1" ;;
    esac
}

# What the runner is doing, in words: "running the tests for job cf_mainline".
#   $1 - a value of CURRENT_STAGE, $2 - a job id; both may be empty.
function stage_label() {
    local stage="$1" job="$2" text=""
    case "$stage" in
        snapshot)    text="listing the virtual devices that are already running" ;;
        launch)      text="launching the virtual device" ;;
        flash)       text="flashing the device" ;;
        device_wait) text="waiting for the device" ;;
        test)        text="running the tests" ;;
        collect)     text="collecting the test logs" ;;
        teardown)    text="deleting the virtual device" ;;
        record)      text="recording the result" ;;
        report)      text="writing the summary of the run" ;;
    esac
    if [[ -n "$text" && -n "$job" ]]; then
        printf '%s for job %s' "$text" "$job"
    elif [[ -n "$text" ]]; then
        printf '%s' "$text"
    elif [[ -n "$job" ]]; then
        printf 'working on job %s' "$job"
    elif [[ "$RUN_READY" == "true" ]]; then
        printf 'between two jobs'
    else
        printf 'starting up'
    fi
}

# 1400 -> "1.4s"
function format_ms() {
    printf '%d.%ds' "$(( $1 / 1000 ))" "$(( $1 % 1000 / 100 ))"
}

# True when the current job is a virtual one that may own a device right now.
function device_may_exist() {
    [[ -n "$CURRENT_JOB_ID" && "$DEVICE_TYPE" == "virtual" \
        && "$JOB_TEARDOWN_DONE" != "true" ]] || return 1
    [[ -n "$SERIAL" || "$LAUNCH_ATTEMPTED" == "true" ]]
}

# From the first signal on, what stdout and stderr point at may be gone: a
# '| tee' dies with the same Ctrl+C, and a closed terminal is simply closed.
# Writing there must cost the message, not the run, so SIGPIPE is ignored, and
# every message is also kept in interrupt.log. SIGTTOU is ignored for the same
# reason: after Ctrl+Z and 'kill %%' the run winds down in the background, and
# a terminal set to 'stty tostop' would otherwise stop it at its next message.
function begin_interrupt_output() {
    trap '' PIPE TTOU
    if [[ "$RUN_READY" == "true" && -z "$INTERRUPT_LOG" ]]; then
        INTERRUPT_LOG="${REPORTS_DIR}/${RUN_ID}/interrupt.log"
        : >> "$INTERRUPT_LOG" 2> /dev/null || INTERRUPT_LOG=""
    fi
}

# Prints one line for the user while a run is being wound down.
#   $1 - info, warn, error or plain    $2 - the text
#   $3 - for error: the exit code to show with it
function interrupt_note() {
    local level="$1" message="$2" line="" fd=2
    case "$level" in
        plain) line="$message"; fd=1 ;;
        info)  line=$(log_info "$message" 2>&1) || true; fd=1 ;;
        error) line=$(log_error "$message" "${3:-0}" 2>&1) || true ;;
        *)     line=$(log_warn "$message" 2>&1) || true ;;
    esac
    if [[ -n "$INTERRUPT_LOG" ]]; then
        printf '%s\n' "$line" >> "$INTERRUPT_LOG" 2> /dev/null || true
    fi
    # When the place it should go to is gone, the terminal is the next best:
    # somebody who pressed Ctrl+C on 'runner | tee log' is still sitting there.
    printf '%s\n' "$line" >&"$fd" 2> /dev/null \
        || { printf '%s\n' "$line" > /dev/tty; } 2> /dev/null \
        || true
}

# What a key press does while the device is being deleted.
function cleanup_skip_hint() {
    printf 'Ctrl+C is ignored for the next %s, so that a repeated key press cannot skip the deletion by accident. After that, Ctrl+C skips it. Ctrl+\\ quits at once.' \
        "$(format_ms "$CLEANUP_GUARD_MS")"
}

# Runs a command or a function where no key press can reach it, and waits for
# it. Returns its exit status.
#
# The command runs in a background subshell that ignores SIGINT, SIGQUIT,
# SIGTERM and SIGHUP, and so does everything it starts. This shell stays in
# charge: on_interrupt() runs while it waits here, and decides what the key
# means. If the answer is "give up", abandon_run() kills the command.
function run_shielded() {
    local status=0
    (
        trap '' INT QUIT TERM HUP
        if [[ -n "$SHIELD_OUTPUT" ]]; then
            exec > "$SHIELD_OUTPUT" 2>&1
        fi
        "$@"
    ) &
    SHIELD_PID=$!
    while true; do
        WAIT_WOKEN=false
        status=0
        wait "$SHIELD_PID" 2> /dev/null || status=$?
        # 'wait' also returns when a trap ran. Asking again is safe: bash gives
        # the same exit status each time.
        if [[ "$WAIT_WOKEN" == "true" ]]; then continue; fi
        if (( status > 128 )) && kill -0 "$SHIELD_PID" 2> /dev/null; then continue; fi
        break
    done
    SHIELD_PID=""
    return "$status"
}

# Waits for a tee that reads a named pipe to finish.
#   $1 - its PID    $2 - the pipe
#   $3 - optional: kill it if it has not finished after this many seconds
function stop_tee() {
    local pid="$1" fifo="$2" grace="${3:-}" unblock tenths=0
    [[ -n "$pid" ]] || return 0
    # If no command ever opened the pipe, tee is still waiting for a writer.
    if [[ -p "$fifo" ]]; then
        { exec {unblock}<> "$fifo" && exec {unblock}>&-; } 2> /dev/null || true
    fi
    if [[ -n "$grace" ]]; then
        while kill -0 "$pid" 2> /dev/null && (( tenths < grace * 10 )); do
            sleep 0.1 || true
            tenths=$(( tenths + 1 ))
        done
        kill -KILL "$pid" 2> /dev/null || true
    fi
    wait "$pid" 2> /dev/null || true
}

# Closes the tee that copies the test stage's output. See stop_tee for $1.
function finish_output_tee() {
    [[ -n "$TEE_PID" ]] || return 0
    stop_tee "$TEE_PID" "${ATEST_PIPE_DIR}/output" "${1:-}"
    TEE_PID=""
    if [[ -n "$ATEST_PIPE_DIR" ]]; then
        rm -rf "$ATEST_PIPE_DIR"
        ATEST_PIPE_DIR=""
    fi
}

# run_shielded, with the command's output going to the terminal and to
# interrupt.log.
#
# The output goes through a tee that ignores the same signals and carries on
# when the terminal is gone ('tee -p'). The command therefore always has
# somewhere to write. acloud is a Python program, and a Python program that
# prints to a terminal that has gone away gets an error instead. The tee also
# ignores Ctrl+Z: what the command prints as it is being paused, including the
# notice that tells the user how to continue, is then shown at once and not
# after the user has continued.
function run_shielded_logged() {
    local status=0 tee_pid=""
    if [[ -z "$INTERRUPT_LOG" ]] \
            || ! CLEANUP_PIPE_DIR=$(mktemp -d 2> /dev/null) \
            || ! mkfifo "${CLEANUP_PIPE_DIR}/output" 2> /dev/null; then
        run_shielded "$@" || status=$?
        return "$status"
    fi
    # The pipe is opened inside the subshell, after the trap. A redirection on
    # the subshell itself is opened before its first command runs, and that
    # waits for the writer: a SIGTERM or SIGHUP in that time would end the tee,
    # and the command below would then wait for a reader for ever.
    (
        trap '' INT QUIT HUP TERM PIPE TSTP
        exec tee -p -a "$INTERRUPT_LOG" < "${CLEANUP_PIPE_DIR}/output"
    ) &
    tee_pid=$!
    DELETION_LOGGED=true
    SHIELD_OUTPUT="${CLEANUP_PIPE_DIR}/output"
    run_shielded "$@" || status=$?
    SHIELD_OUTPUT=""
    stop_tee "$tee_pid" "${CLEANUP_PIPE_DIR}/output" 2
    rm -rf "$CLEANUP_PIPE_DIR"
    CLEANUP_PIPE_DIR=""
    return "$status"
}

# Writes a job's result to the state file, in place of what an earlier run
# left there for that job. Call it through run_shielded: the terminal sends
# Ctrl+C to a 'sed' in the foreground too, and a 'sed' that is killed leaves
# the old lines where they were.
#   $1 - the job    $2 - SUCCESS, COMPLETED_WITH_FAILURES or ERROR
#   $3 - "true" when --fail-fast stops the run at this job
function write_job_state() {
    local job="$1" status="$2" stops_run="${3:-false}"
    sed -i "/^JOB_STATUS_${job}=/d" "$STATE_FILE" 2> /dev/null || true
    sed -i "/^ABORTED_ON=/d" "$STATE_FILE" 2> /dev/null || true
    echo "JOB_STATUS_${job}=${status}" >> "$STATE_FILE"
    if [[ "$stops_run" == "true" ]]; then
        echo "ABORTED_ON=${job}" >> "$STATE_FILE"
    fi
}

# Echoes the command line that continues this run: the one it was started
# with, asking to resume, quoted so that it can be pasted.
function resume_command() {
    local -a kept=()
    local i=0
    while (( i < ${#ORIGINAL_ARGS[@]} )); do
        case "${ORIGINAL_ARGS[$i]}" in
            --resume|--skip-initial-flash) ;;
            --resume-from) i=$(( i + 1 )) ;;
            *) kept+=("${ORIGINAL_ARGS[$i]}") ;;
        esac
        i=$(( i + 1 ))
    done
    printf '%q' "$0"
    (( ${#kept[@]} == 0 )) || printf ' %q' "${kept[@]}"
    printf ' --resume'
}

# Called by run_with_timeout() when a signal arrives while a stage is running
# (see RWT_SIGNAL_HOOK in common_lib.sh). This is the only code that runs at
# that moment, so it is where the user is told what the key did.
function on_stage_signal() {
    local sig="$1" action="$2" key
    key=$(signal_label "$sig")
    case "$action" in
        suspend)
            log_warn "${key}: paused. Everything this step started on this machine is frozen."
            if [[ "$CURRENT_STAGE" == "test" ]]; then
                log_warn "Tests already started on the device keep running and the ${TEST_TIMEOUT} time limit keeps counting, so a long pause can make this job's result unreliable."
            fi
            if [[ "$CLEANING" == "true" ]]; then
                log_warn "Type 'fg' to continue the deletion. Typing 'kill %%' instead would skip it, as Ctrl+C does."
            else
                log_warn "Type 'fg' to continue. To stop the run instead, type 'kill %%'; it works like Ctrl+C."
            fi
            return 0
            ;;
        resume)
            # To stderr, like the lines above: this function also runs inside
            # $( ... ), where stdout is the value a helper hands back.
            log_info "Resumed." >&2
            return 0
            ;;
    esac
    # A helper running in a subshell gets the same signal as the runner's own
    # shell, and that shell reports it. Ctrl+\ is reported by on_interrupt.
    [[ "$BASHPID" == "$$" && "$sig" != "QUIT" ]] || return 0
    begin_interrupt_output
    if [[ "$action" == "kill" ]]; then
        interrupt_note warn "${key} again: killing it at once."
        return 0
    fi
    interrupt_note warn "${key} received while $(stage_label "$CURRENT_STAGE" "$CURRENT_JOB_ID")."
    case "$sig" in
        INT)  interrupt_note warn "Stopping that now. Whatever is still running in ${TIMEOUT_KILL_GRACE} is killed. Press Ctrl+C again to kill it at once." ;;
        HUP)  interrupt_note warn "Stopping that now. Whatever is still running in ${TIMEOUT_KILL_GRACE} is killed." ;;
        *)    interrupt_note warn "Stopping that now. Whatever is still running in ${TIMEOUT_KILL_GRACE} is killed. Send the signal again, or press Ctrl+C, to kill it at once." ;;
    esac
    if ! device_may_exist; then
        interrupt_note warn "After that a summary is printed."
    elif [[ "$KEEP_DEVICE" == "true" ]]; then
        interrupt_note warn "After that the job's virtual device is left running (--keep-device) and a summary is printed."
    else
        interrupt_note warn "After that the job's virtual device is deleted and a summary is printed."
    fi
}

# While the run is being wound down: does this signal mean "give up"? When it
# does not, says why.
#
# Only a device deletion can be given up, and only after the user has been
# told so and CLEANUP_GUARD_MS have passed since. Everything else that happens
# while a run is wound down takes a moment and is not worth skipping.
function cleanup_signal_counts() {
    local sig="$1" now elapsed note key
    # A closed terminal must not cut the cleanup short.
    [[ "$sig" != "HUP" ]] || return 1
    key=$(signal_label "$sig")
    current_time_ms now
    elapsed=$(( now - CLEANUP_STARTED_MS ))
    if [[ "$DELETION_RUNNING" != "true" ]]; then
        note="${key} ignored: the run is already stopping, and no device is being deleted right now, so there is nothing to skip. Ctrl+\\ quits at once."
    elif (( elapsed < 0 || elapsed >= CLEANUP_GUARD_MS )); then
        return 0
    else
        note="${key} ignored. It skips the deletion only when pressed $(format_ms "$(( CLEANUP_GUARD_MS - elapsed ))") from now or later."
    fi
    # At most twice a second: a key held down repeats thirty times a second.
    if (( now - LAST_IGNORED_NOTE_MS >= 500 )); then
        LAST_IGNORED_NOTE_MS="$now"
        interrupt_note warn "$note"
    fi
    return 1
}

# After a cleanup that was skipped or never ran: how to find and delete the
# device by hand.
function leftover_device_advice() {
    device_may_exist || return 0
    [[ "$KEEP_DEVICE" != "true" ]] || return 0
    interrupt_note warn "The virtual device of job ${CURRENT_JOB_ID} may still be running."
    interrupt_note warn "Check with 'acloud list', then delete it with 'acloud delete --instance-names <name>'. Never use '--all': it deletes every device you own."
    if [[ -n "$SERIAL" ]]; then
        interrupt_note warn "It was reachable over adb as ${SERIAL}."
    fi
}

# The last thing an interrupted run prints: what finished, what did not, where
# the files are, and how to carry on.
function print_interrupt_summary() {
    local code="$1"
    local reporter="${SCRIPT_DIR}/reporter/venv/bin/matrix-reporter"
    interrupt_note plain "==========================================================="
    interrupt_note info "Jobs finished before the run stopped: ${TOTAL_SUCCESS} passed, ${TOTAL_COMPLETED_WITH_FAILURES} completed with test failures, ${TOTAL_ERROR} ended with an error."
    if [[ -n "$INTERRUPT_JOB" && "$INTERRUPT_JOB" != "$LAST_RECORDED_JOB" ]]; then
        interrupt_note info "Job ${INTERRUPT_JOB} was not finished. It has no recorded result and runs again when the run is continued."
    fi
    if [[ "$RUN_READY" == "true" ]]; then
        interrupt_note info "Reports so far are in ${REPORTS_DIR}/${RUN_ID}. The matrix report was not generated, because the run did not finish."
        if [[ -x "$reporter" ]]; then
            interrupt_note info "To generate it for the jobs that did finish: $(printf '%q ' "$reporter" --report-dir "${REPORTS_DIR}/${RUN_ID}" --config "$JSON_FILE")"
        fi
    fi
    if [[ "$KEEP_DEVICE" == "true" ]]; then
        if (( ${#KEPT_INSTANCES[@]} > 0 )); then
            interrupt_note warn "Virtual devices were left running because of --keep-device or --reuse-device. Free them when you are done with:"
            interrupt_note warn "  acloud delete --instance-names ${KEPT_INSTANCES[*]}"
        else
            interrupt_note warn "Virtual devices may have been left running because of --keep-device or --reuse-device. Run 'acloud list' to find them, then free each one with 'acloud delete --instance-names <name>'."
        fi
    fi
    if [[ "$DRY_RUN" != "true" && -n "$STATE_FILE" && -s "$STATE_FILE" ]]; then
        interrupt_note info "To continue this run, skipping the jobs that finished:"
        interrupt_note info "  $(resume_command)"
    fi
    if [[ -n "$INTERRUPT_LOG" ]]; then
        if [[ "$DELETION_LOGGED" == "true" ]]; then
            interrupt_note info "These messages, and what the device deletion printed, are also in ${INTERRUPT_LOG}"
        else
            interrupt_note info "These messages are also in ${INTERRUPT_LOG}"
        fi
    fi
    interrupt_note info "Exit status: ${code}."
    interrupt_note plain "==========================================================="
}

# Gives up: kills everything this run started and exits without cleaning up.
# For Ctrl+\ at any time, and for Ctrl+C once a device deletion has been
# running for CLEANUP_GUARD_MS. Never returns.
function abandon_run() {
    local sig="$1" code="$2"
    set +e
    # Nothing may interrupt the last few lines.
    trap '' INT TERM HUP QUIT
    begin_interrupt_output
    if [[ "$sig" == "QUIT" ]]; then
        interrupt_note error "Aborted by $(signal_label "$sig"). Quitting at once, without any further cleanup." "$code"
    else
        interrupt_note error "Device deletion skipped by $(signal_label "$sig")." "$code"
    fi
    # Out of the job table first. bash would otherwise print a "Killed" line
    # for each background job, at a moment of its own choosing.
    disown -a 2> /dev/null
    kill_descendants KILL
    interrupt_note warn "Everything this run started on this machine has been killed."
    leftover_device_advice
    if [[ -z "$INTERRUPT_JOB" ]]; then INTERRUPT_JOB="$CURRENT_JOB_ID"; fi
    print_interrupt_summary "$code"
    exit "$code"
}

# After SIGINT, SIGTERM or SIGHUP: cleans up the current job's device, prints
# the summary and exits. Never returns.
function finish_interrupted_run() {
    set +e
    local status=0 dest=""
    interrupt_note plain "==========================================================="
    interrupt_note warn "Run interrupted by $(signal_label "$INTERRUPT_SIG") while $(stage_label "$INTERRUPT_STAGE" "$INTERRUPT_JOB")."

    # The tee that copies the test stage's output has nothing more to read.
    finish_output_tee 2

    # Keep what the interrupted job printed. Without this it would go with the
    # temporary file.
    if [[ -n "$INTERRUPT_JOB" && -n "$ATEST_LOG_FILE" && -s "$ATEST_LOG_FILE" ]]; then
        dest="${REPORTS_DIR}/${RUN_ID}/${INTERRUPT_JOB}"
        if mkdir -p "$dest" && run_shielded cp "$ATEST_LOG_FILE" "${dest}/runner_stdout.log"; then
            interrupt_note info "What job ${INTERRUPT_JOB} printed before the interrupt is in ${dest}/runner_stdout.log"
        fi
    fi

    if device_may_exist; then
        if [[ "$KEEP_DEVICE" == "true" ]]; then
            interrupt_note warn "The virtual device of job ${CURRENT_JOB_ID} is left running (--keep-device)."
            record_kept_instances
        else
            CURRENT_STAGE="teardown"
            # The state first, the notice second: a key that arrives while
            # the notice is being printed is then answered correctly.
            current_time_ms CLEANUP_STARTED_MS
            DELETION_RUNNING=true
            interrupt_note warn "Deleting the virtual device of job ${CURRENT_JOB_ID}. This can take a few minutes (limit ${DEFAULT_ACLOUD_DELETE_TIMEOUT})."
            interrupt_note warn "$(cleanup_skip_hint)"
            run_shielded_logged teardown_virtual_device || status=$?
            DELETION_RUNNING=false
            if (( status != 0 )); then
                interrupt_note warn "The device deletion step ended unexpectedly (status ${status}). Check 'acloud list' for leftovers."
            else
                interrupt_note info "The device deletion step has ended."
            fi
        fi
        JOB_TEARDOWN_DONE=true
    elif [[ "$INTERRUPT_STAGE" == "flash" ]]; then
        interrupt_note warn "Device ${SERIAL} was being flashed when the run was interrupted. It may be left half flashed."
    fi

    print_interrupt_summary "$INTERRUPT_CODE"
    # Nothing should be left by now. If something is, it does not outlive us.
    disown -a 2> /dev/null
    kill_descendants KILL
    exit "$INTERRUPT_CODE"
}

# Trap handler for SIGINT, SIGTERM, SIGHUP and SIGQUIT.
#   $1 - the signal, without "SIG"    $2 - the exit code that goes with it
function on_interrupt() {
    local sig="$1" code="$2"
    WAIT_WOKEN=true
    if [[ "$sig" == "QUIT" ]]; then
        abandon_run "$sig" "$code"
    fi
    if [[ "$CLEANING" == "true" ]]; then
        if cleanup_signal_counts "$sig"; then
            abandon_run "$sig" "$code"
        fi
        return 0
    fi
    INTERRUPT_SIG="$sig"
    INTERRUPT_CODE="$code"
    INTERRUPT_STAGE="$CURRENT_STAGE"
    INTERRUPT_JOB="$CURRENT_JOB_ID"
    CLEANING=true
    # The terminal may be gone from here on. A message that cannot be printed
    # must cost the message, and not end the script before the cleanup.
    set +e
    begin_interrupt_output
    case "$CURRENT_STAGE" in
        teardown)
            # The job's own device deletion is running. That is the cleanup,
            # so it is left to finish. The main loop then records the job's
            # result and stops.
            current_time_ms CLEANUP_STARTED_MS
            DELETION_RUNNING=true
            interrupt_note warn "$(signal_label "$sig") received while $(stage_label "$CURRENT_STAGE" "$CURRENT_JOB_ID")."
            interrupt_note warn "The deletion is left to finish. Then the job's result is recorded and the run stops, before the next job."
            interrupt_note warn "$(cleanup_skip_hint)"
            if [[ "$sig" == "HUP" ]]; then
                # This deletion was started before the terminal went away, so
                # what it prints still goes there.
                interrupt_note warn "The terminal is gone, and the deletion that is running still prints to it. If that stops it, the device is left behind: check 'acloud list' when you are back."
            fi
            return 0
            ;;
        record)
            # A moment's work, and the job would have to run again without it.
            interrupt_note warn "$(signal_label "$sig") received while $(stage_label "$CURRENT_STAGE" "$CURRENT_JOB_ID")."
            interrupt_note warn "The run stops as soon as that is done."
            return 0
            ;;
    esac
    finish_interrupted_run
}

function parse_args() {
    while (( $# > 0 )); do
        case "$1" in
            -h|--help)
                print_help
                exit 0
                ;;
            --generate-config)
                # The template kind is optional; do not swallow the next flag.
                if [[ -n "${2:-}" && "$2" != -* ]]; then
                    generate_config_template "$2"
                else
                    generate_config_template
                fi
                exit 0
                ;;
            -c|--config)
                shift
                JSON_FILE="$1"
                shift
                ;;
            -od|--output-dir)
                shift
                REPORTS_DIR="$1"
                shift
                ;;
            -j|--job-id)
                shift
                JOB_FILTER="$1"
                shift
                ;;
            -t|--test)
                shift
                TEST_SUITE_OVERRIDE="$1"
                shift
                ;;
            -s|--serial-number)
                shift
                SERIAL_OVERRIDE="$1"
                shift
                ;;
            --dry-run)
                DRY_RUN=true
                shift
                ;;
            --keep-device|--no-teardown)
                KEEP_DEVICE=true
                shift
                ;;
            --reuse-device)
                REUSE_DEVICE=true
                KEEP_DEVICE=true
                shift
                ;;
            --fail-fast)
                FAIL_FAST=true
                shift
                ;;
            --resume)
                RESUME=true
                shift
                ;;
            --resume-from)
                shift
                RESUME_FROM="$1"
                shift
                ;;
            --run-id)
                shift
                USER_RUN_ID="$1"
                shift
                ;;
            --skip-initial-flash)
                SKIP_INITIAL_FLASH=true
                shift
                ;;
            *)
                log_error "Unsupported flag: $1" || true
                print_help
                exit 1
                ;;
        esac
    done
}

# Set traps for cleanup right before starting execution.
# README.md, "Stopping or pausing a run", describes what each key does.
trap cleanup_temp_files EXIT
trap 'on_interrupt INT 130' INT
trap 'on_interrupt TERM 143' TERM
trap 'on_interrupt HUP 129' HUP
trap 'on_interrupt QUIT 131' QUIT
# run_with_timeout() calls this when a signal arrives while a stage is running.
RWT_SIGNAL_HOOK=on_stage_signal

# Dependencies check
if ! check_command "jq"; then
    abort "jq is required but not installed."
fi

parse_args "$@"

if [[ "$RESUME" == "true" && -n "$RESUME_FROM" ]]; then
    abort "Error: --resume and --resume-from are mutually exclusive. Use --resume for automatic continuation, OR --resume-from <job_id> for manual override."
fi

if [[ -z "$JSON_FILE" ]]; then
    abort "No JSON config specified. Please use -c <file>. Run with --generate-config to see a template."
fi

if [[ ! -f "$JSON_FILE" ]]; then
    abort "JSON file not found: $JSON_FILE"
fi

# USER_RUN_ID, JOB_STATUS_MAP and the TOTAL_* counters are declared near the
# top of the file, before the traps.
STATE_FILE="${OUT_DIR}/.run_state_$(basename "${JSON_FILE}" .json)"

if [[ "$RESUME" == "true" || -n "$RESUME_FROM" ]]; then
    if [[ -f "$STATE_FILE" ]]; then
        log_info "Loading state from $STATE_FILE..."
        while IFS='=' read -r key value; do
            if [[ "$key" == "RUN_ID" ]]; then
                SAVED_RUN_ID="$value"
            elif [[ "$key" == "ABORTED_ON" ]]; then
                SAVED_ABORTED_ON="$value"
            elif [[ "$key" == JOB_STATUS_* ]]; then
                job_name="${key#JOB_STATUS_}"
                JOB_STATUS_MAP["$job_name"]="$value"
            fi
        done < "$STATE_FILE"
        if [[ "$RESUME" == "true" && -z "$RESUME_FROM" && -n "${SAVED_ABORTED_ON:-}" ]]; then
            log_info "Found previously aborted job: $SAVED_ABORTED_ON. Will resume from there."
            RESUME_FROM="$SAVED_ABORTED_ON"
        fi
        if [[ -z "$USER_RUN_ID" && -n "${SAVED_RUN_ID:-}" ]]; then
            RUN_ID="$SAVED_RUN_ID"
        fi
    else
        log_warn "State file $STATE_FILE not found. Cannot resume."
    fi
fi

if [[ -n "$USER_RUN_ID" ]]; then
    RUN_ID="$USER_RUN_ID"
fi

mkdir -p "$(dirname "$STATE_FILE")"
if [[ "$RESUME" != "true" && -z "$RESUME_FROM" ]]; then
    # Fresh run, clear state file
    > "$STATE_FILE"
fi
sed -i "/^RUN_ID=/d" "$STATE_FILE" 2>/dev/null || true
echo "RUN_ID=$RUN_ID" >> "$STATE_FILE"

# Create up-front so the reporter still works when every job fails before testing.
mkdir -p "${REPORTS_DIR}/${RUN_ID}"
RUN_READY=true

log_info "Using configuration from $JSON_FILE"
log_info "Run ID: $RUN_ID"

TEST_SUITE="$TEST_SUITE_OVERRIDE"
if [[ -z "$TEST_SUITE" ]]; then
    TEST_SUITE=$(jq -r '.global_config.test_suite // empty' "$JSON_FILE")
    if [[ -z "$TEST_SUITE" ]]; then
        TEST_SUITE="vts_ltp_test_x86_64"
    fi
fi
log_info "Test Suite: $TEST_SUITE"

# Per-job safety nets. These are backstops against a wedged device or transport,
# not normal-path budgets: a healthy cold-cache flash can legitimately take tens
# of minutes because of the artifact download.
FLASH_TIMEOUT=$(jq -r '.global_config.flash_timeout // empty' "$JSON_FILE")
FLASH_TIMEOUT="${FLASH_TIMEOUT:-$DEFAULT_FLASH_TIMEOUT}"
# The same idea for virtual devices. This one is not optional in practice:
# several of the SSH calls acloud makes while booting a device have no timeout
# of their own, so a half dead connection can hold a job forever.
LAUNCH_TIMEOUT=$(jq -r '.global_config.launch_timeout // empty' "$JSON_FILE")
LAUNCH_TIMEOUT="${LAUNCH_TIMEOUT:-$DEFAULT_LAUNCH_TIMEOUT}"
TEST_TIMEOUT=$(jq -r '.global_config.test_timeout // empty' "$JSON_FILE")
TEST_TIMEOUT="${TEST_TIMEOUT:-$DEFAULT_TEST_TIMEOUT}"
# How long to keep looking for the device after it has been flashed and
# rebooted. A bridged device (Pontis) can take tens of seconds to come back.
DEVICE_WAIT_TIMEOUT=$(jq -r '.global_config.device_wait_timeout // empty' "$JSON_FILE")
DEVICE_WAIT_TIMEOUT="${DEVICE_WAIT_TIMEOUT:-$DEFAULT_DEVICE_WAIT_TIMEOUT}"
log_info "Timeouts: flash=${FLASH_TIMEOUT}, launch=${LAUNCH_TIMEOUT}, \
test=${TEST_TIMEOUT}, device_wait=${DEVICE_WAIT_TIMEOUT}"

# Get number of jobs
NUM_JOBS=$(jq '.jobs | length' "$JSON_FILE")

# Pre-flight validation for --resume-from
if [[ -n "$RESUME_FROM" ]]; then
    found_target=false
    for (( i=0; i<$NUM_JOBS; i++ )); do
        PRE_JOB_ID=$(jq -r ".jobs[$i].job_id // empty" "$JSON_FILE")
        if [[ "$PRE_JOB_ID" == "$RESUME_FROM" ]]; then
            found_target=true
            break
        fi
        pre_status="${JOB_STATUS_MAP[$PRE_JOB_ID]:-}"
        if [[ "$pre_status" != "SUCCESS" && "$pre_status" != "COMPLETED_WITH_FAILURES" ]]; then
            abort "Error: Cannot resume from '$RESUME_FROM'. Previous job '$PRE_JOB_ID' is incomplete or has status '$pre_status'. Please run sequentially or remove '$PRE_JOB_ID' from config."
        fi
    done
    if [[ "$found_target" == "false" ]]; then
        abort "Error: --resume-from target '$RESUME_FROM' not found in configuration jobs."
    fi
fi


for (( i=0; i<$NUM_JOBS; i++ )); do
    JOB_ID=$(jq -r ".jobs[$i].job_id // empty" "$JSON_FILE")

    if [[ -n "$RESUME_FROM" ]]; then
        if [[ "$JOB_ID" != "$RESUME_FROM" ]]; then
            status="${JOB_STATUS_MAP[$JOB_ID]:-}"
            if [[ "$status" == "SUCCESS" ]]; then
                TOTAL_SUCCESS+=1
            elif [[ "$status" == "COMPLETED_WITH_FAILURES" ]]; then
                TOTAL_COMPLETED_WITH_FAILURES+=1
            elif [[ "$status" == "ERROR" ]]; then
                TOTAL_ERROR+=1
            fi
            log_info "Skipping Job $JOB_ID (waiting for RESUME_FROM=$RESUME_FROM)..."
            continue
        else
            log_info "Reached RESUME_FROM target: $JOB_ID. Resuming execution."
            RESUME_FROM=""
        fi
    elif [[ "$RESUME" == "true" ]]; then
        status="${JOB_STATUS_MAP[$JOB_ID]:-}"
        if [[ "$status" == "SUCCESS" || "$status" == "COMPLETED_WITH_FAILURES" ]]; then
            log_info "Skipping Job $JOB_ID because it previously completed ($status)."
            if [[ "$status" == "SUCCESS" ]]; then
                TOTAL_SUCCESS+=1
            else
                TOTAL_COMPLETED_WITH_FAILURES+=1
            fi
            continue
        fi
    fi

    if [[ -n "$JOB_FILTER" && "$JOB_ID" != "$JOB_FILTER" ]]; then
        continue
    fi

    DEVICE_TYPE=$(jq -r ".jobs[$i].device_type // empty" "$JSON_FILE")
    DISPLAY_NAME=$(jq -r ".jobs[$i].display_name // empty" "$JSON_FILE")

    echo "==========================================================="
    log_info "Starting Job: $JOB_ID ($DISPLAY_NAME)"
    log_info "Device Type: $DEVICE_TYPE"
    echo "==========================================================="

    # Extract pb
    PB_BRANCH=$(jq -r ".jobs[$i].builds.pb.branch // empty" "$JSON_FILE")
    PB_TARGET=$(jq -r ".jobs[$i].builds.pb.target // empty" "$JSON_FILE")
    PB_BUILD_ID=$(jq -r ".jobs[$i].builds.pb.build_id // empty" "$JSON_FILE")
    PB_URL=""
    if [[ -n "$PB_BRANCH" && -n "$PB_TARGET" ]]; then
        PB_URL="ab://${PB_BRANCH}/${PB_TARGET}/${PB_BUILD_ID:-latest}"
    fi

    # Extract kb
    KB_BRANCH=$(jq -r ".jobs[$i].builds.kb.branch // empty" "$JSON_FILE")
    KB_TARGET=$(jq -r ".jobs[$i].builds.kb.target // empty" "$JSON_FILE")
    KB_BUILD_ID=$(jq -r ".jobs[$i].builds.kb.build_id // empty" "$JSON_FILE")
    KB_URL=""
    if [[ -n "$KB_BRANCH" && -n "$KB_TARGET" ]]; then
        KB_URL="ab://${KB_BRANCH}/${KB_TARGET}/${KB_BUILD_ID:-latest}"
    fi

    # Extract vkb (Vendor Kernel Build)
    VKB_BRANCH=$(jq -r ".jobs[$i].builds.vkb.branch // empty" "$JSON_FILE")
    VKB_TARGET=$(jq -r ".jobs[$i].builds.vkb.target // empty" "$JSON_FILE")
    VKB_BUILD_ID=$(jq -r ".jobs[$i].builds.vkb.build_id // empty" "$JSON_FILE")
    VKB_URL=""
    if [[ -n "$VKB_BRANCH" && -n "$VKB_TARGET" ]]; then
        VKB_URL="ab://${VKB_BRANCH}/${VKB_TARGET}/${VKB_BUILD_ID:-latest}"
    fi

    # Extract sb (System Build / GSI Build)
    SB_BRANCH=$(jq -r ".jobs[$i].builds.sb.branch // empty" "$JSON_FILE")
    SB_TARGET=$(jq -r ".jobs[$i].builds.sb.target // empty" "$JSON_FILE")
    SB_BUILD_ID=$(jq -r ".jobs[$i].builds.sb.build_id // empty" "$JSON_FILE")
    SB_URL=""
    if [[ -n "$SB_BRANCH" && -n "$SB_TARGET" ]]; then
        SB_URL="ab://${SB_BRANCH}/${SB_TARGET}/${SB_BUILD_ID:-latest}"
    fi

    LAUNCH_ARGS=()
    if [[ -n "$PB_URL" ]]; then LAUNCH_ARGS+=("-pb" "$PB_URL"); fi
    if [[ -n "$KB_URL" ]]; then LAUNCH_ARGS+=("-kb" "$KB_URL"); fi
    if [[ -n "$VKB_URL" ]]; then LAUNCH_ARGS+=("-vkb" "$VKB_URL"); fi
    if [[ -n "$SB_URL" ]]; then LAUNCH_ARGS+=("-sb" "$SB_URL"); fi

    if [[ -n "$PB_URL" ]]; then log_info "Platform Build: $PB_URL"; fi
    if [[ -n "$KB_URL" ]]; then log_info "Kernel Build: $KB_URL"; fi
    if [[ -n "$VKB_URL" ]]; then log_info "Vendor Kernel Build: $VKB_URL"; fi
    if [[ -n "$SB_URL" ]]; then log_info "System/GSI Build: $SB_URL"; fi

    if [[ "$DRY_RUN" == "true" ]]; then
        log_info "[DRY RUN] Would launch $DEVICE_TYPE device and run tests."
        continue
    fi

    SERIAL=""
    JOB_FAILED=false
    TESTS_FAILED=false
    INSTANCES_BEFORE_LAUNCH=""
    LAUNCH_ATTEMPTED=false
    # From here on the job may come to own a device. The signal handlers go by
    # these three.
    CURRENT_JOB_ID="$JOB_ID"
    CURRENT_STAGE=""
    JOB_TEARDOWN_DONE=false

    if [[ "$DEVICE_TYPE" == "virtual" ]]; then
        skip_launch=false

        if [[ "$REUSE_DEVICE" == "true" && -f "$DEVICE_STATE_FILE" ]]; then
            saved_serial=$(grep "^${JOB_ID}=" "$DEVICE_STATE_FILE" | cut -d'=' -f2) || true
            if [[ -n "$saved_serial" ]]; then
                log_info "Found saved device for $JOB_ID: $saved_serial. Checking liveness..."
                if adb devices | grep -q -w "${saved_serial}.*device"; then
                    log_info "Device $saved_serial is alive. Skipping launch_cvd.sh."
                    SERIAL="$saved_serial"
                    skip_launch=true
                else
                    log_warn "Saved device $saved_serial is dead or missing. Launching a new one..."
                    sed -i "/^${JOB_ID}=/d" "$DEVICE_STATE_FILE" 2>/dev/null || true
                fi
            fi
        fi

        if [[ "$skip_launch" == "false" ]]; then
            CVD_SERIAL_FILE=$(mktemp)
            CVD_REPORT_FILE=$(mktemp)
            # Note what is already running. If the launch has to be killed there
            # will be no acloud report, and this is the only way left to tell
            # which instance it created.
            CURRENT_STAGE="snapshot"
            INSTANCES_BEFORE_LAUNCH=$(acloud_instance_names)
            LAUNCH_ATTEMPTED=true
            CURRENT_STAGE="launch"
            log_info "Launching virtual device (timeout ${LAUNCH_TIMEOUT})..."

            set +e
            run_with_timeout "$LAUNCH_TIMEOUT" \
                "${LAUNCH_CVD_SCRIPT}" "${LAUNCH_ARGS[@]}" \
                -so "$CVD_SERIAL_FILE" -rf "$CVD_REPORT_FILE"
            LAUNCH_STATUS=$?
            set -e
            CURRENT_STAGE=""

            if (( LAUNCH_STATUS == EXIT_TIMEOUT )); then
                fail_job "Launching virtual device timed out after ${LAUNCH_TIMEOUT}."
            elif [[ $LAUNCH_STATUS -ne 0 ]] || [[ ! -f "$CVD_SERIAL_FILE" ]] || [[ ! -s "$CVD_SERIAL_FILE" ]]; then
                fail_job "Failed to obtain Cuttlefish serial number or launch failed."
            else
                SERIAL=$(cat "$CVD_SERIAL_FILE")
                log_info "Obtained CVD Serial: $SERIAL"
                mkdir -p "$(dirname "$DEVICE_STATE_FILE")"
                if [[ -f "$DEVICE_STATE_FILE" ]]; then
                    sed -i "/^${JOB_ID}=/d" "$DEVICE_STATE_FILE" 2>/dev/null || true
                fi
                echo "${JOB_ID}=${SERIAL}" >> "$DEVICE_STATE_FILE"
            fi
            rm -f "$CVD_SERIAL_FILE"
            CVD_SERIAL_FILE=""
        fi
    elif [[ "$DEVICE_TYPE" == "physical" ]]; then
        SERIAL="${SERIAL_OVERRIDE}"
        if [[ -z "$SERIAL" ]]; then
            SERIAL=$(jq -r ".jobs[$i].serial_port // empty" "$JSON_FILE")
        fi
        if [[ -z "$SERIAL" ]]; then
            fail_job "serial_port not defined for physical job $JOB_ID and no -s provided."
        else
            skip_flash=false
            if [[ "$SKIP_INITIAL_FLASH" == "true" ]]; then
                log_info "Skipping flash for physical device $SERIAL (--skip-initial-flash requested)."
                skip_flash=true
                SKIP_INITIAL_FLASH=false # Turn it off after the first use
            fi
            if [[ "$skip_flash" == "false" ]]; then
                log_info "Flashing physical device with serial: $SERIAL (timeout ${FLASH_TIMEOUT})..."
                CURRENT_STAGE="flash"
                set +e
                run_with_timeout "$FLASH_TIMEOUT" \
                    "${FLASH_DEVICE_SCRIPT}" -s "$SERIAL" "${LAUNCH_ARGS[@]}"
                LAUNCH_STATUS=$?
                set -e
                CURRENT_STAGE=""
                if (( LAUNCH_STATUS == EXIT_TIMEOUT )); then
                    fail_job "Flashing physical device timed out after ${FLASH_TIMEOUT}."
                elif (( LAUNCH_STATUS != 0 )); then
                    fail_job "Flashing physical device failed."
                fi
            fi
        fi
    else
        fail_job "Unknown device type '$DEVICE_TYPE' for job $JOB_ID"
    fi

    if [[ "$JOB_FAILED" == "false" && -n "$SERIAL" ]]; then
        log_info "Initializing device context for $SERIAL (wait up to ${DEVICE_WAIT_TIMEOUT})..."
        CURRENT_STAGE="device_wait"
        if ! device_util::init "$SERIAL" "$DEVICE_WAIT_TIMEOUT"; then
            fail_job "Failed to initialize device_util for serial $SERIAL"
        else
            adb_serial=$(device_util::get_adb_serial)
            if [[ -z "$adb_serial" ]]; then
                fail_job "Could not resolve ADB serial for device $SERIAL"
            else
                log_info "Running tests on ADB device $adb_serial (timeout ${TEST_TIMEOUT})..."
                ATEST_LOG_FILE=$(mktemp)

                # Run test. Its output is copied to ATEST_LOG_FILE through a
                # named pipe rather than '| tee', so that run_with_timeout runs
                # in this shell and not in a pipeline subshell. A signal then
                # reaches on_interrupt as soon as the test stage has stopped.
                ATEST_PIPE_DIR=$(mktemp -d)
                mkfifo "${ATEST_PIPE_DIR}/output"
                # This tee is in the runner's process group and gets every
                # terminal signal the runner gets. If it died first, the test
                # stage would hit a broken pipe and fall apart before its
                # processes could be found. '-p' keeps it copying to the file
                # when the terminal is gone. It ignores Ctrl+Z as well, so that
                # what was printed just before a pause is not held back. The
                # pipe is opened after the trap: see run_shielded_logged.
                (
                    trap '' INT QUIT HUP TERM PIPE TSTP
                    exec tee -p "$ATEST_LOG_FILE" < "${ATEST_PIPE_DIR}/output"
                ) &
                TEE_PID=$!
                CURRENT_STAGE="test"
                set +e
                # The redirection is done inside the child. On the function
                # call it would apply to this shell as well.
                run_with_timeout "$TEST_TIMEOUT" \
                    bash -c 'exec "$@" > "$0" 2>&1' "${ATEST_PIPE_DIR}/output" \
                    "${RUN_TEST_SCRIPT}" --no-force-wifi-connection -ta --no-fail-fast -s "$adb_serial" -t "$TEST_SUITE"
                TEST_STATUS=$?
                set -e
                CURRENT_STAGE="collect"
                if (( TEST_STATUS == EXIT_TIMEOUT )); then
                    # A process the test stage left behind may still hold the
                    # pipe open. Do not wait for it.
                    finish_output_tee 2
                else
                    finish_output_tee
                fi

                if [[ $TEST_STATUS -ne 0 ]]; then
                    if grep -q -E "Passed: [0-9]+, Failed: [0-9]+" "$ATEST_LOG_FILE"; then
                        log_warn "Tests completed with failures for job $JOB_ID."
                        TESTS_FAILED=true
                    elif (( TEST_STATUS == EXIT_TIMEOUT )); then
                        fail_job "Tests timed out after ${TEST_TIMEOUT} for job $JOB_ID."
                    else
                        fail_job "run_test_only.sh crashed or failed to run tests for job $JOB_ID (Exit $TEST_STATUS)."
                    fi
                fi

                # Parse ATest stdout for log directory
                # Expected format: Test logs: /tmp/atest_result_chihsheng/20260901_151720_7bzv8uvp/log
                # Finding nothing is normal when atest timed out or crashed
                # before printing that line. The script runs under 'set -e'
                # with 'pipefail', so the failing grep would end the whole run
                # instead of just this job. Keep going with an empty path.
                ATEST_LOG_DIR=$(grep 'Test logs:' "$ATEST_LOG_FILE" \
                    | awk '{print $3}' | sed 's|/log$||' | head -n 1) || true

                # When run by a coding agent, atest mutes its own stdout, so
                # "Test logs:" never shows up. Fall back to the line it prints
                # before going quiet:
                #   Atest results and logs directory: /tmp/atest_result_<user>/<run>
                # That line is printed up front, even if atest gets killed
                # later, so only trust it when test_result has content. The
                # pattern has no '^' because the line can start mid-line.
                if [[ ! -d "$ATEST_LOG_DIR" ]]; then
                    atest_results_dir=$(sed -n 's/.*Atest results and logs directory: //p' \
                        "$ATEST_LOG_FILE" | head -n 1) || true
                    if [[ -n "$atest_results_dir" && -s "${atest_results_dir}/test_result" ]]; then
                        ATEST_LOG_DIR="$atest_results_dir"
                    fi
                fi

                REPORT_DEST="${REPORTS_DIR}/${RUN_ID}/${JOB_ID}"
                mkdir -p "$REPORT_DEST"

                log_info "Preserving runner stdout to ${REPORT_DEST}/runner_stdout.log"
                cp "$ATEST_LOG_FILE" "${REPORT_DEST}/runner_stdout.log"

                if [[ -n "$ATEST_LOG_DIR" && -d "$ATEST_LOG_DIR" ]]; then
                    log_info "Copying test logs from $ATEST_LOG_DIR to $REPORT_DEST"
                    cp -r "$ATEST_LOG_DIR"/. "$REPORT_DEST"/
                else
                    log_warn "Could not extract ATest log directory or directory does not exist."
                fi

                rm -f "$ATEST_LOG_FILE"
                ATEST_LOG_FILE=""
            fi
        fi
    fi

    CURRENT_STAGE=""
    if [[ "$DEVICE_TYPE" == "virtual" ]]; then
        if [[ "$KEEP_DEVICE" == "true" ]]; then
            log_info "Skipping virtual device teardown (--keep-device)."
            record_kept_instances
        else
            # Through run_shielded, so that a key pressed now cannot kill the
            # helpers that work out which device to delete. If a signal does
            # arrive, on_interrupt lets this deletion finish, and the run stops
            # at the end of this job.
            CURRENT_STAGE="teardown"
            run_shielded teardown_virtual_device \
                || log_warn "The device teardown ended unexpectedly. Check 'acloud list' for leftovers."
        fi
    fi
    # The job owns no device any more. Its result is recorded next, and a
    # signal that arrives meanwhile waits until that is done: see on_interrupt.
    # The state file is written through run_shielded, so that the key cannot
    # kill the 'sed' that does it either.
    CURRENT_STAGE="record"
    DELETION_RUNNING=false
    JOB_TEARDOWN_DONE=true

    if [[ -n "$CVD_REPORT_FILE" ]]; then
        rm -f "$CVD_REPORT_FILE"
        CVD_REPORT_FILE=""
    fi

    if [[ "$JOB_FAILED" == "false" && "$TESTS_FAILED" == "false" ]]; then
        log_info "Job $JOB_ID completed successfully."
        TOTAL_SUCCESS+=1
        run_shielded write_job_state "$JOB_ID" SUCCESS
        LAST_RECORDED_JOB="$JOB_ID"
    elif [[ "$JOB_FAILED" == "false" && "$TESTS_FAILED" == "true" ]]; then
        log_warn "Job $JOB_ID completed, but some tests failed."
        TOTAL_COMPLETED_WITH_FAILURES+=1
        run_shielded write_job_state "$JOB_ID" COMPLETED_WITH_FAILURES
        LAST_RECORDED_JOB="$JOB_ID"
    else
        log_error "Job $JOB_ID failed setup or crashed." || true
        TOTAL_ERROR+=1
        run_shielded write_job_state "$JOB_ID" ERROR "$FAIL_FAST"
        LAST_RECORDED_JOB="$JOB_ID"
        # Option B for fail-fast: only abort on ERROR (not COMPLETED_WITH_FAILURES)
        if [[ "$FAIL_FAST" == "true" ]]; then
            log_error "Aborting entirely due to ERROR in job $JOB_ID (--fail-fast)." || true
            FAIL_FAST_ABORTED=true
            break
        else
            # Not when a signal is waiting: the run is about to stop.
            if [[ -z "$INTERRUPT_SIG" ]]; then
                log_warn "Continuing to next job (default behavior)."
            fi
        fi
    fi

    CURRENT_STAGE=""
    CURRENT_JOB_ID=""
    # A signal arrived while this job's device was being deleted or its result
    # recorded. Both were left to finish. The run stops here.
    if [[ -n "$INTERRUPT_SIG" ]]; then
        finish_interrupted_run
    fi
done

# The same, when '--fail-fast' left the loop first.
CURRENT_STAGE=""
CURRENT_JOB_ID=""
if [[ -n "$INTERRUPT_SIG" ]]; then
    finish_interrupted_run
fi
CURRENT_STAGE="report"

echo "==========================================================="
if [[ "$DRY_RUN" == "true" ]]; then
    log_info "Dry run completed."
else
    log_info "Matrix Run Summary:"
    log_info "TOTAL SUCCESS: $TOTAL_SUCCESS"
    log_info "TOTAL COMPLETED_WITH_FAILURES: $TOTAL_COMPLETED_WITH_FAILURES"
    log_info "TOTAL ERROR: $TOTAL_ERROR"
    if [[ "$FAIL_FAST_ABORTED" == "true" ]]; then
        log_error "Matrix execution was aborted early due to --fail-fast." || true
    fi
    if [[ $TOTAL_ERROR -eq 0 ]]; then
        if [[ $TOTAL_COMPLETED_WITH_FAILURES -eq 0 ]]; then
            log_info "All executed jobs completed successfully with 0 test failures."
        else
            log_warn "All jobs completed, but some had test failures."
        fi
    else
        log_error "$TOTAL_ERROR jobs encountered infra errors/crashes. Please check logs." || true
    fi
    log_info "Reports are saved in ${REPORTS_DIR}/${RUN_ID}"

    REPORTER_BIN="${SCRIPT_DIR}/reporter/venv/bin/matrix-reporter"
    if [[ -x "$REPORTER_BIN" ]]; then
        log_info "Generating Matrix Report..."
        "$REPORTER_BIN" --report-dir "${REPORTS_DIR}/${RUN_ID}" --config "$JSON_FILE" || log_warn "Failed to generate matrix report."
    else
        log_warn "Matrix reporter not found. To enable it, run 'make setup' in the mixed_build_test_runner directory."
    fi
fi

if [[ "$KEEP_DEVICE" == "true" ]]; then
    log_warn "Virtual devices were kept alive due to --keep-device or --reuse-device."
    if (( ${#KEPT_INSTANCES[@]} > 0 )); then
        mapfile -t KEPT_INSTANCES < <(printf '%s\n' "${KEPT_INSTANCES[@]}" | sort -u)
        # Naming them explicitly matters: 'acloud delete --all' would also take
        # out devices this run never touched.
        log_warn "Free them when you are done with:"
        log_warn "  acloud delete --instance-names ${KEPT_INSTANCES[*]}"
    else
        log_warn "Run 'acloud list' to find them, then free each one with 'acloud delete --instance-names <name>'."
    fi
fi
echo "==========================================================="

if [[ $TOTAL_ERROR -gt 0 || "$FAIL_FAST_ABORTED" == "true" ]]; then
    exit 1
fi
