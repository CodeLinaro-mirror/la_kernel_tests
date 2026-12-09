#!/usr/bin/env bash
# Tests for what mixed_build_test_runner.sh does when a key is pressed, a
# signal is sent or the terminal is closed while a run is in progress.
#
# What has to hold:
#   * the step that is running stops, together with everything it started
#   * the virtual device of the interrupted job is deleted, and no other one
#   * the user is told at once what the key did and what can be done next
#   * no job is recorded with a result it did not earn, and none loses one
#
# The keys are pressed on a real pseudo-terminal, through
# ../../tests/fixtures/pty_driver.py: a terminal sends Ctrl+C to every process
# in the foreground at once, which 'kill' does not. The runner is the sandbox
# copy, where every command that would touch a device or the cloud is a stub.

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNNER_DIR="$(dirname "${TESTS_DIR}")"
TOOLS_DIR="$(dirname "${RUNNER_DIR}")"
export TOOLS_DIR
SHUNIT2_PATH="${TOOLS_DIR}/../../../external/shflags/lib/shunit2"

# shellcheck source=../../tests/fixtures/matrix_sandbox.sh
source "${TOOLS_DIR}/tests/fixtures/matrix_sandbox.sh"
# shellcheck source=../../tests/fixtures/pty_helpers.sh
source "${TOOLS_DIR}/tests/fixtures/pty_helpers.sh"

# A device the user already had running, and the one a launch creates.
BYSTANDER="ins-aaaa1111-16391145-aosp-cf-x86-64-only-phone"
OURS="ins-cccc3333-16407304-aosp-cf-x86-64-only-phone"

TMPROOT=""
SANDBOX=""
STATE=""
CONFIG=""
TRANSCRIPT=""
REPORT_DIR=""
STATE_FILE=""
RUN=""

oneTimeSetUp() {
    local tool
    for tool in jq python3 timeout; do
        if ! command -v "$tool" > /dev/null 2>&1; then
            echo "FATAL ERROR: ${tool} is required" >&2
            exit 1
        fi
    done
    TMPROOT="$(mktemp -d)"
    SANDBOX="${TMPROOT}/sandbox"
    STATE="${SANDBOX}/state"
    CONFIG="${SANDBOX}/matrix.json"
    TRANSCRIPT="${TMPROOT}/transcript"
    REPORT_DIR="${STATE}/reports/sig"
    STATE_FILE="${SANDBOX}/tools/mixed_build_test_runner/out/.run_state_matrix"
    RUN="${SANDBOX}/tools/mixed_build_test_runner/mixed_build_test_runner.sh"
    RUN+=" -c ${CONFIG} -od ${STATE}/reports --run-id sig"
}

oneTimeTearDown() {
    [[ -n "$TMPROOT" && -d "$TMPROOT" ]] || return 0
    kill_recorded "$STATE"/*.pid
    rm -rf "$TMPROOT"
}

# Every test starts from a fresh sandbox: two virtual jobs, a device that
# answers on adb, and one device in the cloud that is not ours.
setUp() {
    kill_recorded "$STATE"/*.pid
    make_sandbox "$SANDBOX"
    printf '127.0.0.1:6520\tdevice\n' > "${STATE}/adb_devices"
    printf '%s\n' "$BYSTANDER" > "${STATE}/acloud_instances"
    make_two_virtual_jobs_config "$CONFIG"
    : > "$TRANSCRIPT"
}

# Plays steps on a pseudo-terminal whose shell finds the stubs first (see
# pty_driver.py for the steps). What the terminal showed ends up in
# $TRANSCRIPT.
#   drive [--env KEY=VALUE]... -- STEP...
#
# When the steps are done the driver kills whatever is left in the terminal's
# session, so "did the run leave anything behind?" has to be asked of the
# driver. Asking afterwards would always be answered with no. A stand-in that
# moved to a session of its own, as the one for TradeFed does, is out of the
# driver's reach: assert_gone is for those.
function drive() {
    local -a options=()
    local status
    while [[ "$1" != "--" ]]; do
        options+=("$1" "$2")
        shift 2
    done
    shift
    python3 "$PTY_DRIVER" --transcript "$TRANSCRIPT" --left-running "${TMPROOT}/left_running" \
        --env "PATH=${SANDBOX}/bin:${PATH}" --env "STUB_STATE_DIR=${STATE}" \
        --env "STUB_NEW_INSTANCE=${OURS}" --env "TIMEOUT_KILL_GRACE=2s" \
        "${options[@]}" "$@" 2> "${TMPROOT}/driver.err"
    status=$?
    assertEquals "the steps did not play out: $(cat "${TMPROOT}/driver.err")" 0 "$status"
    if (( status == 0 )); then
        assertEquals "still running on the terminal when the steps were done" \
            "" "$(cat "${TMPROOT}/left_running")"
    fi
}

# The steps that show the exit status of the command that just ended, as
# "RC=<n>", once the prompt is back.
SHOW_STATUS=('expect@30:PROMPT> ' 'line:echo "RC=$?"' 'expect:RC=[0-9]+')

function assert_seen() {
    grep -qE -- "$1" "$TRANSCRIPT"
    assertEquals "the terminal should have shown /$1/" 0 $?
}

function assert_not_seen() {
    grep -qE -- "$1" "$TRANSCRIPT"
    assertNotEquals "the terminal should not have shown /$1/" 0 $?
}

function assert_logged() {
    grep -qE -- "$1" "${REPORT_DIR}/interrupt.log" 2> /dev/null
    assertEquals "interrupt.log should hold /$1/" 0 $?
}

# assert_gone <name>.pid...: these stand-ins were started and none is running.
function assert_gone() {
    local name status
    local -a files=()
    for name in "$@"; do
        files+=("${STATE}/${name}")
        assertTrue "${name} was never written, so that stand-in did not start" \
            "[[ -s '${STATE}/${name}' ]]"
    done
    all_gone "${files[@]}" 2> "${TMPROOT}/still_running"
    status=$?
    assertEquals "$(cat "${TMPROOT}/still_running")" 0 "$status"
}

function acloud_calls() { cat "${STATE}/acloud.log" 2> /dev/null; }
function delete_calls() { grep '^acloud delete' "${STATE}/acloud.log" 2> /dev/null || true; }
# The results in the state file, on one line: "JOB_STATUS_job_one=SUCCESS ".
function recorded_results() { grep -v '^RUN_ID=' "$STATE_FILE" 2> /dev/null | tr '\n' ' '; }
function deletion_finished() { [[ -s "${STATE}/acloud_delete.done" ]]; }

# Puts a stand-in for the report generator where the runner looks for it. It
# writes down its arguments in state/reporter.log.
function install_reporter_stub() {
    local bin="${SANDBOX}/tools/mixed_build_test_runner/reporter/venv/bin"
    mkdir -p "$bin"
    printf '#!/usr/bin/env bash\necho "$*" >> "%s/reporter.log"\n' "$STATE" \
        > "${bin}/matrix-reporter"
    chmod +x "${bin}/matrix-reporter"
}

# What must be true of every run that was interrupted, whatever the key.
#   $1 - the exit status it should have ended with
function assert_interrupted_run() {
    local code="$1"
    # At the start of a line, or right after the prompt when SHOW_STATUS asked.
    assert_seen "(^|> )RC=${code}\$"
    assert_seen "Exit status: ${code}\\."
    # A handler that reads an unset variable ends the script with a shell
    # error instead of a cleanup.
    assert_not_seen 'unbound variable|command not found|syntax error'
    # bash's own notices about the background jobs it lost.
    assert_not_seen ' Killed | Terminated '
    # The report is for runs that finished.
    assert_not_seen 'Generating Matrix Report'
    assertFalse "'acloud delete --all' was issued" \
        "grep -q -- '--all' '${STATE}/acloud.log'"
    assertFalse "a device this run did not create was deleted" \
        "grep -q '^acloud delete.*${BYSTANDER}' '${STATE}/acloud.log'"
    assertFalse "the run was recorded as aborted by --fail-fast" \
        "grep -q '^ABORTED_ON=' '${STATE_FILE}'"
}

# --- Ctrl+C while a step runs ------------------------------------------------

test_ctrl_c_while_a_device_is_launched() {
    drive --env LAUNCH_STUB_MODE=hang -- \
        "line:${RUN}; echo RC=\$?" 'expect:launch_cvd stub: mode=hang' 'sleep:0.3' \
        'key:ctrl-c' 'expect@30:RC=[0-9]+'
    assert_interrupted_run 130
    # Said when the key was pressed, not when the step had ended.
    assert_seen 'Ctrl\+C received while launching the virtual device for job job_one\.'
    assert_seen 'Whatever is still running in 2s is killed\. Press Ctrl\+C again to kill it at once\.'
    assert_seen "After that the job's virtual device is deleted and a summary is printed\\."
    assert_seen 'Run interrupted by Ctrl\+C while launching the virtual device for job job_one\.'
    assert_gone launch.pid launch_grandchild.pid
    # A killed launch leaves no report: the device is the one that appeared.
    assertEquals "acloud delete --instance-names ${OURS}" "$(delete_calls)"
    assert_seen 'Job job_one was not finished\.'
    assert_not_seen 'Starting Job: job_two'
    assertEquals "no job has a recorded result" "" "$(recorded_results)"
    assert_seen '--run-id sig --resume$'
    assert_logged 'Run interrupted by Ctrl\+C'
    assert_logged 'Exit status: 130\.'
}

test_ctrl_c_while_the_tests_run() {
    install_reporter_stub
    drive --env TEST_STUB_MODE=atest -- \
        "line:${RUN}; echo RC=\$?" 'expect:\[atest\] tick 3' 'key:ctrl-c' 'expect@30:RC=[0-9]+'
    assert_interrupted_run 130
    assert_seen 'Ctrl\+C received while running the tests for job job_one\.'
    assert_gone run_test_only.pid atest.pid tf.pid
    assertEquals "acloud delete --adb-port 6520" "$(delete_calls)"
    assert_seen 'What job job_one printed before the interrupt is in '
    assertTrue "what the job had printed was kept" \
        "grep -q 'atest. tick 3' '${REPORT_DIR}/job_one/runner_stdout.log'"
    assert_seen 'These messages, and what the device deletion printed, are also in '
    assert_logged 'Tearing down virtual device'
    # The report is for runs that finished. The summary says how to make one.
    assertFalse "the report generator was run" "[[ -e '${STATE}/reporter.log' ]]"
    assert_seen 'To generate it for the jobs that did finish: .*/matrix-reporter --report-dir '
    assert_not_seen 'Starting Job: job_two'
    assertEquals "no job has a recorded result" "" "$(recorded_results)"
}

test_test_harness_that_ignores_ctrl_c_is_killed_after_the_grace_period() {
    drive --env TEST_STUB_MODE=atest --env STUB_TF=stubborn -- \
        "line:${RUN}; echo RC=\$?" 'expect:\[atest\] tick 3' 'key:ctrl-c' 'expect@30:RC=[0-9]+'
    assert_interrupted_run 130
    assert_gone run_test_only.pid atest.pid tf.pid
    assertEquals "acloud delete --adb-port 6520" "$(delete_calls)"
}

test_second_ctrl_c_kills_the_step_at_once() {
    # The grace period is longer than this test waits, so only the second key
    # can end the step in time.
    drive --env TEST_STUB_MODE=atest --env STUB_TF=stubborn --env TIMEOUT_KILL_GRACE=120s -- \
        "line:${RUN}; echo RC=\$?" 'expect:\[atest\] tick 3' 'key:ctrl-c' \
        'expect:Press Ctrl\+C again to kill it at once' 'sleep:0.6' 'key:ctrl-c' \
        'expect@20:RC=[0-9]+'
    assert_interrupted_run 130
    assert_seen 'Ctrl\+C again: killing it at once\.'
    assert_gone run_test_only.pid atest.pid tf.pid
    assertEquals "the device is deleted all the same" \
        "acloud delete --adb-port 6520" "$(delete_calls)"
}

test_ctrl_c_while_the_running_devices_are_listed() {
    drive --env ACLOUD_LIST_SECONDS=60 -- \
        "line:${RUN}; echo RC=\$?" "file@20:${STATE}/acloud_list.pid" 'sleep:0.2' \
        'key:ctrl-c' 'expect@30:RC=[0-9]+'
    assert_interrupted_run 130
    assert_seen 'Run interrupted by Ctrl\+C while listing the virtual devices that are already running for job job_one\.'
    assert_gone acloud_list.pid
    assertEquals "nothing was launched, so nothing is deleted" "" "$(delete_calls)"
}

test_ctrl_c_while_waiting_for_the_device() {
    : > "${STATE}/adb_devices"
    drive -- \
        "line:${RUN}; echo RC=\$?" 'expect@20:Still waiting for device' 'sleep:0.5' \
        'key:ctrl-c' 'expect@30:RC=[0-9]+'
    assert_interrupted_run 130
    assert_seen 'Run interrupted by Ctrl\+C while waiting for the device for job job_one\.'
    assertEquals "acloud delete --adb-port 6520" "$(delete_calls)"
}

test_ctrl_c_while_a_physical_device_is_flashed() {
    make_config "$CONFIG" physical
    drive --env FLASH_STUB_MODE=hang -- \
        "line:${RUN}; echo RC=\$?" 'expect:flash stub: mode=hang' 'sleep:0.2' \
        'key:ctrl-c' 'expect@30:RC=[0-9]+'
    assert_interrupted_run 130
    assert_seen 'Ctrl\+C received while flashing the device for job job_one\.'
    assert_seen 'After that a summary is printed\.'
    assert_seen 'Device 127\.0\.0\.1:6520 was being flashed when the run was interrupted\. It may be left half flashed\.'
    assert_gone flash.pid
    assertEquals "a physical job never calls acloud" "" "$(acloud_calls)"
}

test_ctrl_c_before_anything_was_started() {
    # The first thing a run does to its state file is held open for a while.
    install_pausing_sed "$SANDBOX"
    drive --env SED_STUB_PAUSE_ON=RUN_ID= --env SED_STUB_PAUSE_SECONDS=10 -- \
        "line:${RUN}; echo RC=\$?" "file@20:${STATE}/sed.pid" 'sleep:0.2' \
        'key:ctrl-c' 'expect@30:RC=[0-9]+'
    assert_interrupted_run 130
    assert_seen 'Run interrupted by Ctrl\+C while starting up\.'
    assertEquals "nothing was asked of acloud" "" "$(acloud_calls)"
    assertFalse "a run that never started left a reports directory" "[[ -e '${REPORT_DIR}' ]]"
}

test_keep_device_is_honoured() {
    drive --env TEST_STUB_MODE=atest -- \
        "line:${RUN} --keep-device; echo RC=\$?" 'expect:\[atest\] tick 3' 'key:ctrl-c' \
        'expect@30:RC=[0-9]+'
    assert_interrupted_run 130
    assert_seen "After that the job's virtual device is left running \\(--keep-device\\) and a summary is printed\\."
    assert_seen 'The virtual device of job job_one is left running \(--keep-device\)\.'
    assertEquals "the device was not deleted" "" "$(delete_calls)"
    # The summary names the device, and the command to continue keeps the flag.
    assert_seen 'acloud delete --instance-names ins-stub01-16407304-target'
    assert_seen '--run-id sig --keep-device --resume$'
}

# --- Ctrl+C while the device is being deleted --------------------------------

test_ctrl_c_right_after_the_deletion_started_is_ignored_and_says_so() {
    # The time in which Ctrl+C does not count is set far longer than the
    # deletion takes, so the second key is inside it for certain.
    drive --env TEST_STUB_MODE=atest --env ACLOUD_DELETE_STUB_MODE=slow \
        --env ACLOUD_DELETE_SECONDS=2 --env CLEANUP_GUARD_MS=600000 -- \
        "line:${RUN}; echo RC=\$?" 'expect:\[atest\] tick 3' 'key:ctrl-c' \
        'expect@20:acloud stub: deleting, step 1 of' 'key:ctrl-c' 'expect@30:RC=[0-9]+'
    assert_interrupted_run 130
    # Told before the key was pressed ...
    assert_seen 'Ctrl\+C is ignored for the next 600\.0s, so that a repeated key press cannot skip the deletion by accident\. After that, Ctrl\+C skips it\. Ctrl\+\\ quits at once\.'
    # ... and again when it was.
    assert_seen 'Ctrl\+C ignored\. It skips the deletion only when pressed [0-9]+\.[0-9]s from now or later\.'
    assertTrue "the deletion was cut short" deletion_finished
    assert_seen 'The device deletion step has ended\.'
}

test_ctrl_c_later_in_the_deletion_skips_it_and_says_how_to_finish_by_hand() {
    # No time at all in which Ctrl+C does not count: the second key skips.
    drive --env TEST_STUB_MODE=atest --env ACLOUD_DELETE_STUB_MODE=slow \
        --env ACLOUD_DELETE_SECONDS=120 --env CLEANUP_GUARD_MS=0 -- \
        "line:${RUN}; echo RC=\$?" 'expect:\[atest\] tick 3' 'key:ctrl-c' \
        'expect@20:acloud stub: deleting, step 2 of' 'key:ctrl-c' 'expect@30:RC=[0-9]+'
    assert_interrupted_run 130
    assert_seen 'Device deletion skipped by Ctrl\+C\.'
    assert_seen 'Everything this run started on this machine has been killed\.'
    assert_seen 'The virtual device of job job_one may still be running\.'
    assert_seen "then delete it with 'acloud delete --instance-names <name>'\\. Never use '--all'"
    assert_seen 'It was reachable over adb as 127\.0\.0\.1:6520\.'
    assert_gone acloud_delete.pid
    assertFalse "the deletion ran to its end" deletion_finished
}

test_impatient_key_presses_do_not_skip_the_deletion() {
    # Three keys in a third of a second, with nothing changed from the
    # defaults. Wherever they land, the device must be deleted.
    drive --env TEST_STUB_MODE=atest --env ACLOUD_DELETE_STUB_MODE=slow \
        --env ACLOUD_DELETE_SECONDS=3 -- \
        "line:${RUN}; echo RC=\$?" 'expect:\[atest\] tick 3' 'key:ctrl-c' 'sleep:0.15' \
        'key:ctrl-c' 'sleep:0.15' 'key:ctrl-c' 'expect@30:RC=[0-9]+'
    assert_interrupted_run 130
    assertTrue "the deletion was cut short" deletion_finished
    assert_gone run_test_only.pid atest.pid tf.pid
}

test_ctrl_backslash_while_the_device_is_deleted_quits_at_once() {
    drive --env TEST_STUB_MODE=atest --env ACLOUD_DELETE_STUB_MODE=slow \
        --env ACLOUD_DELETE_SECONDS=120 -- \
        "line:${RUN}; echo RC=\$?" 'expect:\[atest\] tick 3' 'key:ctrl-c' \
        'expect@20:acloud stub: deleting, step 2 of' 'key:ctrl-backslash' 'expect@30:RC=[0-9]+'
    assert_interrupted_run 131
    assert_seen 'Aborted by Ctrl\+\\\. Quitting at once, without any further cleanup\.'
    assert_seen 'The virtual device of job job_one may still be running\.'
    assert_gone acloud_delete.pid
    assertFalse "the deletion ran to its end" deletion_finished
}

# --- A signal that arrives while a job is being wrapped up --------------------

test_ctrl_c_while_a_finished_job_deletes_its_device() {
    drive --env ACLOUD_DELETE_STUB_MODE=slow --env ACLOUD_DELETE_SECONDS=2 -- \
        "line:${RUN}; echo RC=\$?" 'expect@20:acloud stub: deleting, step 2 of' \
        'key:ctrl-c' 'expect@30:RC=[0-9]+'
    assert_interrupted_run 130
    assert_seen 'Ctrl\+C received while deleting the virtual device for job job_one\.'
    assert_seen "The deletion is left to finish\\. Then the job's result is recorded and the run stops, before the next job\\."
    assert_seen 'Ctrl\+C is ignored for the next 2\.0s'
    assertTrue "the deletion was cut short" deletion_finished
    assertEquals "the device was deleted once" "acloud delete --adb-port 6520" "$(delete_calls)"
    # The tests had finished: the job keeps the result it earned.
    assertEquals "JOB_STATUS_job_one=SUCCESS " "$(recorded_results)"
    assert_seen 'Jobs finished before the run stopped: 1 passed'
    assert_not_seen 'Job job_one was not finished'
    assert_not_seen 'Starting Job: job_two'
    # That deletion had started before the key, so its output is not in the
    # file, and the summary does not say it is.
    assert_seen 'These messages are also in '
}

test_second_ctrl_c_skips_the_deletion_of_a_finished_job_too() {
    drive --env ACLOUD_DELETE_STUB_MODE=slow --env ACLOUD_DELETE_SECONDS=120 \
        --env CLEANUP_GUARD_MS=0 -- \
        "line:${RUN}; echo RC=\$?" 'expect@20:acloud stub: deleting, step 2 of' \
        'key:ctrl-c' 'expect:The deletion is left to finish' 'sleep:0.3' \
        'key:ctrl-c' 'expect@30:RC=[0-9]+'
    assert_interrupted_run 130
    assert_seen 'Device deletion skipped by Ctrl\+C\.'
    assert_seen 'The virtual device of job job_one may still be running\.'
    assert_gone acloud_delete.pid
    # Its device may be left behind, so the job does not count as done.
    assertEquals "no job has a recorded result" "" "$(recorded_results)"
    assert_seen 'Job job_one was not finished\.'
}

test_ctrl_c_while_a_result_is_recorded_waits_for_it() {
    # What an earlier run left behind that --fail-fast stopped at this job.
    # Recording the new result means taking both lines out first.
    mkdir -p "$(dirname "$STATE_FILE")"
    printf 'RUN_ID=sig\nJOB_STATUS_job_one=ERROR\nABORTED_ON=job_one\n' > "$STATE_FILE"
    # Every sed that edits the state file is held open for two seconds: one
    # when the run starts, and two when a job's result is recorded. The keys
    # are pressed while those two wait. A terminal sends Ctrl+C to them as
    # well, so they only get to do their work if the runner keeps it away.
    install_pausing_sed "$SANDBOX"
    drive --env SED_STUB_PAUSE_ON=.run_state_ --env SED_STUB_PAUSE_SECONDS=2 -- \
        "line:${RUN} --resume; echo RC=\$?" 'expect@30:Job job_one completed successfully' \
        'sleep:0.4' 'key:ctrl-c' 'expect@5:The run stops as soon as that is done' \
        'sleep:0.4' 'key:ctrl-c' 'expect@30:RC=[0-9]+'
    assert_interrupted_run 130
    assert_seen 'Ctrl\+C received while recording the result for job job_one\.'
    # The second key had nothing to skip, and said so.
    assert_seen 'Ctrl\+C ignored: the run is already stopping, and no device is being deleted right now, so there is nothing to skip\. Ctrl\+\\ quits at once\.'
    # The old result and the old ABORTED_ON are gone (assert_interrupted_run
    # looks for the latter), and the new result is there once.
    assertEquals "JOB_STATUS_job_one=SUCCESS " "$(recorded_results)"
    assert_not_seen 'Job job_one was not finished'
    assert_not_seen 'Starting Job: job_two'
}

# --- Ctrl+\ -------------------------------------------------------------------

test_ctrl_backslash_quits_at_once_without_cleaning_up() {
    drive --env TEST_STUB_MODE=atest -- \
        "line:${RUN}; echo RC=\$?" 'expect:\[atest\] tick 3' 'key:ctrl-backslash' \
        'expect@30:RC=[0-9]+'
    assert_interrupted_run 131
    assert_seen 'Aborted by Ctrl\+\\\. Quitting at once, without any further cleanup\.'
    assert_seen 'Everything this run started on this machine has been killed\.'
    assert_seen 'The virtual device of job job_one may still be running\.'
    assert_gone run_test_only.pid atest.pid tf.pid
    assertEquals "no device was deleted" "" "$(delete_calls)"
    assert_not_seen 'Starting Job: job_two'
    assertEquals "no job has a recorded result" "" "$(recorded_results)"
}

# --- Ctrl+Z -------------------------------------------------------------------

test_ctrl_z_pauses_the_step_and_fg_continues_it() {
    drive --env TEST_STUB_MODE=atest -- \
        "line:${RUN}" 'expect:\[atest\] tick 3' 'key:ctrl-z' 'expect@5:Stopped' \
        'absent@1.2:\[atest\] tick' 'line:fg' 'expect@5:\[atest\] tick' \
        'key:ctrl-c' "${SHOW_STATUS[@]}"
    assert_interrupted_run 130
    assert_seen 'Ctrl\+Z: paused\. Everything this step started on this machine is frozen\.'
    assert_seen 'the 3h time limit keeps counting'
    assert_seen "Type 'fg' to continue\\. To stop the run instead, type 'kill %%'; it works like Ctrl\\+C\\."
    assert_seen 'Resumed\.'
    assert_gone run_test_only.pid atest.pid tf.pid
    assertEquals "acloud delete --adb-port 6520" "$(delete_calls)"
}

test_kill_of_the_paused_run_works_like_ctrl_c() {
    drive --env TEST_STUB_MODE=atest -- \
        "line:${RUN}" 'expect:\[atest\] tick 3' 'key:ctrl-z' 'expect@5:Stopped' \
        'line:kill %%' 'expect@30:Exit status: [0-9]+' \
        'line:wait; echo "RC=$?"' 'expect@10:RC=[0-9]+'
    assert_seen 'SIGTERM received while running the tests for job job_one\.'
    assert_seen 'Exit status: 143\.'
    assert_not_seen 'unbound variable'
    assert_gone run_test_only.pid atest.pid tf.pid
    assertEquals "acloud delete --adb-port 6520" "$(delete_calls)"
}

test_ctrl_z_while_the_device_is_deleted_says_how_to_continue() {
    # The notice is waited for before 'fg' is typed: it has to be there while
    # the run is paused, not after somebody has worked out how to continue.
    drive --env TEST_STUB_MODE=atest --env ACLOUD_DELETE_STUB_MODE=slow \
        --env ACLOUD_DELETE_SECONDS=3 -- \
        "line:${RUN}" 'expect:\[atest\] tick 3' 'key:ctrl-c' \
        'expect@20:acloud stub: deleting, step 2 of' 'key:ctrl-z' \
        "expect@5:Type 'fg' to continue the deletion\\. Typing 'kill %%' instead would skip it, as Ctrl\\+C does\\." \
        'absent@1.2:acloud stub: deleting, step' 'line:fg' \
        'expect@30:Exit status: [0-9]+' "${SHOW_STATUS[@]}"
    assert_interrupted_run 130
    assert_seen 'Ctrl\+Z: paused\. Everything this step started on this machine is frozen\.'
    assert_seen 'Stopped'
    assert_seen 'Resumed\.'
    assertTrue "the deletion was cut short" deletion_finished
}

test_what_a_pause_prints_stays_off_the_runners_stdout() {
    # A helper that runs inside $( ... ) gets the key too, and there stdout
    # is the value it hands back. So with stdout sent to a file, everything
    # about the pause still has to show on the terminal.
    drive --env TEST_STUB_MODE=atest -- \
        "line:${RUN} > ${STATE}/stdout.txt" "file@30:${STATE}/tf.pid" 'sleep:0.5' \
        'key:ctrl-z' "expect@5:Type 'fg' to continue" 'expect@5:Stopped' 'line:fg' \
        'expect@5:Resumed\.' 'key:ctrl-c' "${SHOW_STATUS[@]}"
    assert_seen '(^|> )RC=130$'
    assertTrue "the runner's stdout did not go to the file" \
        "grep -q 'Starting Job: job_one' '${STATE}/stdout.txt'"
    assertFalse "a line about the pause went to the runner's stdout" \
        "grep -qE 'paused|Resumed' '${STATE}/stdout.txt'"
    assert_gone run_test_only.pid atest.pid tf.pid
    assertEquals "acloud delete --adb-port 6520" "$(delete_calls)"
}

# --- SIGTERM, a closed terminal, a pipe ----------------------------------------

test_sigterm_sent_to_the_runner_alone() {
    drive --env TEST_STUB_MODE=atest -- \
        "line:bash -c 'echo \$\$ > ${STATE}/runner.pid; exec \"\$@\"' -- ${RUN}; echo RC=\$?" \
        'expect:\[atest\] tick 3' "signal:TERM:${STATE}/runner.pid" 'expect@30:RC=[0-9]+'
    assert_interrupted_run 143
    assert_seen 'SIGTERM received while running the tests for job job_one\.'
    assert_seen 'Send the signal again, or press Ctrl\+C, to kill it at once\.'
    assert_gone run_test_only.pid atest.pid tf.pid
    assertEquals "acloud delete --adb-port 6520" "$(delete_calls)"
}

test_closed_terminal_still_deletes_the_device() {
    # The wrapper outlives the terminal and writes down how the runner ended.
    drive --env TEST_STUB_MODE=atest --env ACLOUD_DELETE_STUB_MODE=slow \
        --env ACLOUD_DELETE_SECONDS=1 -- \
        "line:bash -c 'trap : HUP; \"\$@\"; echo \$? > ${STATE}/rc' -- ${RUN}" \
        'expect:\[atest\] tick 3' 'hangup' "file@30:${STATE}/rc"
    assertEquals "the runner's exit status" "129" "$(cat "${STATE}/rc")"
    assert_gone run_test_only.pid atest.pid tf.pid
    assertTrue "the deletion was cut short" deletion_finished
    assertEquals "acloud delete --adb-port 6520" "$(delete_calls)"
    # Nobody was left to read the messages. They are in the file.
    assert_logged 'SIGHUP \(the terminal was closed\) received while running the tests for job job_one\.'
    assert_logged 'acloud stub: deleted'
    assert_logged 'Exit status: 129\.'
}

test_closed_terminal_while_a_finished_job_deletes_its_device() {
    # From here on every line the runner prints fails to print. That must
    # not end it: the deletion finishes, and the job's result is recorded.
    drive --env ACLOUD_DELETE_STUB_MODE=slow --env ACLOUD_DELETE_SECONDS=2 -- \
        "line:bash -c 'trap : HUP; \"\$@\"; echo \$? > ${STATE}/rc' -- ${RUN}" \
        'expect@20:acloud stub: deleting, step 2 of' 'hangup' "file@30:${STATE}/rc"
    assertEquals "the runner's exit status" "129" "$(cat "${STATE}/rc")"
    assertTrue "the deletion was cut short" deletion_finished
    assertEquals "the device was deleted once" "acloud delete --adb-port 6520" "$(delete_calls)"
    assertEquals "JOB_STATUS_job_one=SUCCESS " "$(recorded_results)"
    assertEquals "only the first job was ever launched" "1" \
        "$(wc -l < "${STATE}/launch_argv.log")"
    assert_logged 'SIGHUP \(the terminal was closed\) received while deleting the virtual device for job job_one\.'
    assert_logged 'The terminal is gone, and the deletion that is running still prints to it\.'
    assert_logged 'Exit status: 129\.'
}

test_output_piped_into_tee() {
    # tee dies of the same Ctrl+C, and takes the runner's stdout and stderr
    # with it. The run must still be wound down, and the messages must still
    # reach the person at the terminal.
    drive --env TEST_STUB_MODE=atest --env ACLOUD_DELETE_STUB_MODE=slow \
        --env ACLOUD_DELETE_SECONDS=1 -- \
        "line:${RUN} 2>&1 | tee ${STATE}/piped.txt" 'expect:\[atest\] tick 3' 'key:ctrl-c' \
        'expect@30:PROMPT> ' 'line:echo "RC=${PIPESTATUS[0]}"' 'expect:RC=[0-9]+'
    assert_interrupted_run 130
    assert_seen 'Ctrl\+C received while running the tests for job job_one\.'
    assert_gone run_test_only.pid atest.pid tf.pid
    assertTrue "the deletion was cut short" deletion_finished
    assert_logged 'acloud stub: deleted'
    assert_logged 'Exit status: 130\.'
}

# --- Afterwards ----------------------------------------------------------------

test_interrupted_run_can_be_resumed() {
    # The first job finishes. The second one hangs in its launch and is
    # interrupted there.
    drive --env LAUNCH_STUB_HANG_FROM=2 -- \
        "line:${RUN}; echo RC=\$?" 'expect@30:launch_cvd stub: mode=hang' 'sleep:0.3' \
        'key:ctrl-c' 'expect@30:RC=[0-9]+' \
        "line:unset LAUNCH_STUB_HANG_FROM; ${RUN} --resume; echo RC2=\$?" 'expect@60:RC2=[0-9]+'
    assert_seen '^RC=130$'
    assert_seen 'Jobs finished before the run stopped: 1 passed, 0 completed with test failures, 0 ended with an error\.'
    assert_seen 'Job job_two was not finished\. It has no recorded result and runs again when the run is continued\.'
    assert_seen 'Skipping Job job_one because it previously completed \(SUCCESS\)'
    assert_seen '^RC2=0$'
    assertEquals "JOB_STATUS_job_one=SUCCESS JOB_STATUS_job_two=SUCCESS " "$(recorded_results)"
}

test_test_timeout_does_not_wait_for_a_process_that_keeps_the_output_open() {
    if [[ -n "${SKIP_SLOW:-}" ]]; then
        startSkipping
        assertTrue "waits for a real deadline" true
        return 0
    fi
    # No key here. The stand-in for TradeFed ignores the deadline's SIGTERM
    # and keeps the test stage's output open, as a stuck TradeFed does.
    make_two_virtual_jobs_config "$CONFIG" '"test_timeout": "3s"'
    drive --env TEST_STUB_MODE=atest --env STUB_TF=holder -- \
        "line:${RUN} -j job_one; echo RC=\$?" 'expect@40:RC=[0-9]+'
    assert_seen 'Tests timed out after 3s for job job_one\.'
    assert_seen '^RC=1$'
    assertEquals "acloud delete --adb-port 6520" "$(delete_calls)"
    assertEquals "JOB_STATUS_job_one=ERROR " "$(recorded_results)"
    # Known gap: after a deadline, unlike after a signal, a process that moved
    # to a session of its own is not killed. The stand-in is still there.
    kill_recorded "${STATE}/tf.pid"
}

test_run_without_any_signal_is_as_before() {
    install_reporter_stub
    drive -- "line:${RUN}; echo RC=\$?" 'expect@60:RC=[0-9]+'
    assert_seen '^RC=0$'
    assert_seen 'TOTAL SUCCESS: 2'
    assertEquals "JOB_STATUS_job_one=SUCCESS JOB_STATUS_job_two=SUCCESS " "$(recorded_results)"
    assertEquals "each job deleted its own device, by adb port" \
        "acloud delete --adb-port 6520|acloud delete --adb-port 6520|" \
        "$(delete_calls | tr '\n' '|')"
    assertEquals "the report generator ran once, on this run" \
        "--report-dir ${REPORT_DIR} --config ${CONFIG}" "$(cat "${STATE}/reporter.log")"
    assertFalse "interrupt.log was written without an interrupt" \
        "[[ -e '${REPORT_DIR}/interrupt.log' ]]"
    assert_not_seen 'interrupt|Ctrl\+'
}

# --- Load shunit2 ---
if [[ ! -f "${SHUNIT2_PATH}" ]]; then
    echo "FATAL ERROR: Cannot find required library '$SHUNIT2_PATH'" >&2
    exit 1
fi
# shellcheck source=/dev/null
. "${SHUNIT2_PATH}"
