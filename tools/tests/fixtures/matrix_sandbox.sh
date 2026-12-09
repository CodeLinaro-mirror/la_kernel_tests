#!/usr/bin/env bash
# Builds a throwaway copy of kernel/tests/tools where every external command
# is a stub, so mixed_build_test_runner.sh can be driven end to end without
# touching a real device or the cloud.
#
# Usage: source this file, then call make_sandbox <dir>.
#
# Layout created under <dir>:
#   tools/                          real common_lib.sh and lib/device_util.sh
#   tools/launch_cvd.sh             stub, behaviour from LAUNCH_STUB_MODE
#   tools/flash_device.sh           stub, behaviour from FLASH_STUB_MODE
#   tools/run_test_only.sh          stub, behaviour from TEST_STUB_MODE
#   tools/fake_atest.py             stand-in for atest, used by TEST_STUB_MODE=atest
#   tools/mixed_build_test_runner/  the script under test
#   bin/                            stubs for adb, acloud, pontis (put on PATH)
#   state/                          scratch space the stubs write to
#
# The stubs that can run for a while record their PID in state/<name>.pid, so a
# test can check afterwards that nothing was left running.

# The caller must export TOOLS_DIR (kernel/tests/tools).
REAL_TOOLS="${TOOLS_DIR:?matrix_sandbox.sh needs TOOLS_DIR}"

function make_sandbox() {
    local root="$1"
    rm -rf "$root"
    mkdir -p "$root/tools/lib" "$root/tools/mixed_build_test_runner" \
             "$root/bin" "$root/state"

    cp "$REAL_TOOLS/common_lib.sh" "$root/tools/"
    cp "$REAL_TOOLS/lib/device_util.sh" "$root/tools/lib/"
    cp "$REAL_TOOLS/mixed_build_test_runner/mixed_build_test_runner.sh" \
       "$root/tools/mixed_build_test_runner/"
    chmod +x "$root/tools/mixed_build_test_runner/mixed_build_test_runner.sh"

    # --- launch_cvd.sh stub -------------------------------------------------
    # 'hang' starts a grandchild too, so a test can prove the timeout kills the
    # whole process group and not just the script it launched.
    # LAUNCH_STUB_HANG_FROM=N turns the Nth launch of a run, and every later
    # one, into a 'hang', so that the jobs before it can finish.
    cat > "$root/tools/launch_cvd.sh" <<'STUB'
#!/usr/bin/env bash
set -u
STATE="${STUB_STATE_DIR:?}"
MODE="${LAUNCH_STUB_MODE:-success}"
SERIAL_OUT=""
REPORT_OUT=""
prev=""
for a in "$@"; do
    case "$prev" in
        -so|--serial-out) SERIAL_OUT="$a" ;;
        -rf|--report-file) REPORT_OUT="$a" ;;
    esac
    prev="$a"
done
echo "$@" >> "$STATE/launch_argv.log"
echo "$$" > "$STATE/launch.pid"
if [[ -n "${LAUNCH_STUB_HANG_FROM:-}" ]] \
        && (( $(wc -l < "$STATE/launch_argv.log") >= LAUNCH_STUB_HANG_FROM )); then
    MODE="hang"
fi
echo "launch_cvd stub: mode=$MODE"

# Model acloud creating the remote instance. This happens before anything can
# fail, which is why a killed launch leaves an instance behind with no report.
if [[ -n "${STUB_NEW_INSTANCE:-}" ]]; then
    echo "$STUB_NEW_INSTANCE" >> "$STATE/acloud_instances"
fi
# Somebody else starting a device in another terminal while we launch. It is
# not ours, whatever its build id says.
if [[ -n "${STUB_CONCURRENT_INSTANCE:-}" ]]; then
    echo "$STUB_CONCURRENT_INSTANCE" >> "$STATE/acloud_instances"
fi

function write_report() {
    local status="$1" key="$2"
    [[ -z "$REPORT_OUT" ]] && return 0
    mkdir -p "$(dirname "$REPORT_OUT")"
    cat > "$REPORT_OUT" <<EOF
{"command":"create","status":"$status","errors":[],
 "data":{"$key":[{"instance_name":"${STUB_INSTANCE:-ins-stub01-16407304-target}",
                  "device_serial":"${STUB_SERIAL:-127.0.0.1:6520}"}]}}
EOF
}

case "$MODE" in
    hang)
        # A grandchild in the same process group, like acloud's ssh.
        sleep 3000 &
        echo "$!" > "$STATE/launch_grandchild.pid"
        sleep 3000
        ;;
    bootfail)
        # acloud stopped on its own, so it managed to write a report.
        write_report BOOT_FAIL devices_failing_boot
        exit 3
        ;;
    plainfail)
        exit 1
        ;;
    emptyserial)
        write_report SUCCESS devices
        : > "$SERIAL_OUT"
        exit 0
        ;;
    *)
        write_report SUCCESS devices
        [[ -n "$SERIAL_OUT" ]] && echo "${STUB_SERIAL:-127.0.0.1:6520}" > "$SERIAL_OUT"
        exit 0
        ;;
esac
STUB

    # --- flash_device.sh stub ----------------------------------------------
    cat > "$root/tools/flash_device.sh" <<'STUB'
#!/usr/bin/env bash
set -u
echo "$$" > "${STUB_STATE_DIR:?}/flash.pid"
case "${FLASH_STUB_MODE:-success}" in
    hang) echo "flash stub: mode=hang"; sleep 3000 ;;
    fail) exit 1 ;;
    *)    echo "flash stub ok"; exit 0 ;;
esac
STUB

    # --- run_test_only.sh stub ---------------------------------------------
    # TEST_STUB_MODE picks the behaviour:
    #   success   passes and prints a log path (the default)
    #   nologline passes but prints no log path, like an atest that died early
    #   crash     fails with no log path and no result counts
    #   hang      never returns, to exercise the test timeout
    #
    # The remaining modes print what a real atest prints. It names its results
    # directory twice: once before it starts, and again as "Test logs:" when
    # it has finished.
    #   terminal    passes the way atest does for a person, with both lines
    #   agent       passes the way atest does under a coding agent: results go
    #               to stderr and stdout is muted, so there is no "Test logs:"
    #               and the directory is only named when atest exits
    #   agent_noisy the same, made hard to read (see the stub)
    #   noresult    names its directory and then dies before writing results,
    #               like an atest that is killed by the test timeout
    #
    # And one mode that behaves like atest when a signal arrives:
    #   atest       runs tools/fake_atest.py, which starts a stand-in for
    #               TradeFed in a session of its own and passes only SIGINT on
    #               to it, as atest does. STUB_TF=stubborn makes that stand-in
    #               ignore SIGINT and SIGTERM. STUB_TF=holder makes it also
    #               keep the test stage's output open, like a process that a
    #               timed out test stage leaves behind.
    cat > "$root/tools/run_test_only.sh" <<'STUB'
#!/usr/bin/env bash
set -u
MODE="${TEST_STUB_MODE:-success}"
echo "$$" > "${STUB_STATE_DIR:?}/run_test_only.pid"

# The directory a real atest writes to. test_result is there from the start
# and stays empty until atest finishes.
function start_results_dir() {
    RESULTS_DIR="${STUB_STATE_DIR:?}/atest_result/run"
    rm -rf "$RESULTS_DIR"
    mkdir -p "$RESULTS_DIR/log"
    : > "$RESULTS_DIR/test_result"
    echo "stub atest log" > "$RESULTS_DIR/atest.log"
}
function name_results_dir() {
    echo "Atest results and logs directory: ${RESULTS_DIR}"
    echo "Or use: ${RESULTS_DIR%/*}/CURRENT"
}
function finish_results_dir() {
    echo '{"stub": "result"}' > "$RESULTS_DIR/test_result"
}

case "$MODE" in
    hang)
        sleep 3000
        ;;
    crash)
        echo "atest: some internal error" >&2
        exit 1
        ;;
    nologline)
        echo "Passed: 1, Failed: 0"
        exit 0
        ;;
    terminal)
        start_results_dir
        name_results_dir
        echo "Passed: 1, Failed: 0"
        finish_results_dir
        echo "Test logs: ${RESULTS_DIR}/log"
        exit 0
        ;;
    agent)
        start_results_dir
        echo "Passed: 1, Failed: 0" >&2
        finish_results_dir
        name_results_dir
        exit 0
        ;;
    agent_noisy)
        start_results_dir
        echo "Passed: 1, Failed: 0" >&2
        # Test output that happens to mention the other line.
        echo "    Test logs: ${STUB_STATE_DIR}/no_such_dir/log" >&2
        finish_results_dir
        # stderr is in the middle of a line when atest exits and flushes.
        printf 'Test Result uploaded to http://ab/I0' >&2
        name_results_dir
        exit 0
        ;;
    noresult)
        start_results_dir
        name_results_dir
        exit 143
        ;;
    atest)
        python3 "$(dirname "$0")/fake_atest.py"
        status=$?
        echo "run_test_only stub: atest ended with status ${status}"
        exit "$status"
        ;;
    *)
        echo "Passed: 1, Failed: 0"
        # Must be a real readable directory, because the runner copies it.
        LOGDIR="${STUB_STATE_DIR:?}/atest_logs/log"
        mkdir -p "$LOGDIR"
        echo "stub" > "${LOGDIR%/log}/result.txt"
        echo "Test logs: ${LOGDIR}"
        exit 0
        ;;
esac
STUB

    # --- atest stand-in -----------------------------------------------------
    # What matters about atest here is what it does with a signal, so that part
    # is copied from tools/asuite/atest: test_runner_base.py starts TradeFed
    # with start_new_session=True and installs a SIGINT handler that prints two
    # lines and passes SIGINT on to TradeFed's process group, and atest_main.py
    # wraps stdout so that every printed line is also written to a log file.
    # The handler must not flush: the real one does not, and a handler that
    # flushes can fail when the signal arrives twice.
    cat > "$root/tools/fake_atest.py" <<'STUB'
import logging
import os
import signal
import subprocess
import sys
import time

STATE = os.environ["STUB_STATE_DIR"]
MODE = os.environ.get("STUB_TF", "normal")


class StreamToLogger:
    """As atest_main._StreamToLogger: print to the stream, log each full line."""

    def __init__(self, logger, level, printer):
        self._logger = logger
        self._level = level
        self._printer = printer
        self._buffers = []

    def write(self, buf):
        self._printer.write(buf)
        if not buf:
            return
        full = "".join(self._buffers) + buf
        self._buffers.clear()
        lines = full.split("\n")
        for line in lines[:-1]:
            self._logger.log(self._level, line)
        if lines[-1]:
            self._buffers.append(lines[-1])

    def flush(self):
        self._printer.flush()


logging.basicConfig(filename=os.path.join(STATE, "fake_atest.log"),
                    level=logging.DEBUG, force=True)
sys.stdout = StreamToLogger(logging.getLogger(""), 25, sys.stdout)
sys.stderr = StreamToLogger(logging.getLogger(""), 45, sys.stderr)

tradefed = 'echo $$ > "$STUB_STATE_DIR/tf.pid"; '
if MODE in ("stubborn", "holder"):
    tradefed += 'trap "" INT TERM; '
tradefed += 'while :; do echo tick >> "$STUB_STATE_DIR/tf.log"; sleep 0.2; done'
# TradeFed's output goes to a file, as in atest's default mode. In 'holder'
# mode it inherits the test stage's output instead.
output = None if MODE == "holder" else open(os.path.join(STATE, "tf_output.log"), "w")
proc = subprocess.Popen(tradefed, start_new_session=True, shell=True,
                        stderr=subprocess.STDOUT, stdout=output)
with open(os.path.join(STATE, "atest.pid"), "w") as handle:
    handle.write(str(os.getpid()))
handler_runs = os.open(os.path.join(STATE, "atest_handler_runs"),
                       os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)


def signal_handler(_signal_number, _frame):
    os.write(handler_runs, b"x")  # for the tests: one byte per run of the handler
    print("Process ID: %s", proc.pid)
    try:
        logging.info("Ctrl-C received. Killing process group ID: %s", os.getpgid(proc.pid))
        print("Info: Ctrl-C received. Killing process group ID: %s" % os.getpgid(proc.pid))
        os.killpg(os.getpgid(proc.pid), signal.SIGINT)
    except ProcessLookupError as error:
        print("Info: %s" % error)


signal.signal(signal.SIGINT, signal_handler)
count = 0
while proc.poll() is None:
    count += 1
    # Unbuffered, so that a test can see the stage is running.
    os.write(1, ("[atest] tick %d\n" % count).encode())
    time.sleep(0.2)
print("[atest] the test harness has ended")
STUB

    # --- adb stub -----------------------------------------------------------
    # Only the subcommands device_util.sh actually uses.
    cat > "$root/bin/adb" <<'STUB'
#!/usr/bin/env bash
set -u
STATE="${STUB_STATE_DIR:?}"
case "${1:-}" in
    devices)
        echo "List of devices attached"
        if [[ -f "$STATE/adb_devices" ]]; then cat "$STATE/adb_devices"; fi
        ;;
    wait-for-device) exit 0 ;;
    -s)
        # 'adb -s <serial> <cmd>'
        case "${3:-}" in
            get-state) echo "device" ;;
            shell)     echo "" ;;
            *)         echo "" ;;
        esac
        ;;
    *) echo "" ;;
esac
exit 0
STUB

    # --- acloud stub --------------------------------------------------------
    # ACLOUD_DELETE_STUB_MODE: ok (the default), hang, explode, or slow, which
    # prints a line every quarter of a second for ACLOUD_DELETE_SECONDS
    # (default 3) and then writes state/acloud_delete.done.
    # ACLOUD_LIST_SECONDS makes 'list' take that long.
    cat > "$root/bin/acloud" <<'STUB'
#!/usr/bin/env bash
set -u
STATE="${STUB_STATE_DIR:?}"
echo "acloud $*" >> "$STATE/acloud.log"
case "${1:-}" in
    list)
        if [[ -n "${ACLOUD_LIST_SECONDS:-}" ]]; then
            echo "$$" > "$STATE/acloud_list.pid"
            sleep "$ACLOUD_LIST_SECONDS"
        fi
        if [[ -f "$STATE/acloud_instances" ]]; then
            n=0
            while read -r name; do
                [[ -z "$name" ]] && continue
                n=$(( n + 1 ))
                echo "[$n]device serial: 127.0.0.1:$(( 6520 + n )) cvd-1 ($name) elapsed time: 0:05:00"
            done < "$STATE/acloud_instances"
        fi
        ;;
    delete)
        echo "$$" > "$STATE/acloud_delete.pid"
        if [[ "${ACLOUD_DELETE_STUB_MODE:-ok}" == "hang" ]]; then sleep 3000; fi
        if [[ "${ACLOUD_DELETE_STUB_MODE:-ok}" == "explode" ]]; then
            echo "acloud.errors.GetGceZoneError: Can't get zone" >&2
            exit 157
        fi
        if [[ "${ACLOUD_DELETE_STUB_MODE:-ok}" == "slow" ]]; then
            steps=$(( ${ACLOUD_DELETE_SECONDS:-3} * 4 ))
            for (( step = 1; step <= steps; step++ )); do
                echo "acloud stub: deleting, step ${step} of ${steps}"
                sleep 0.25
            done
            echo "acloud stub: deleted"
            echo "done" > "$STATE/acloud_delete.done"
        fi
        ;;
esac
exit 0
STUB

    # --- pontis stub --------------------------------------------------------
    # No bridged devices: keeps device_util.sh on its plain adb path.
    cat > "$root/bin/pontis" <<'STUB'
#!/usr/bin/env bash
printf 'BRIDGE\tID\tTYPE\tPORT\n'
exit 0
STUB

    chmod +x "$root/tools/launch_cvd.sh" "$root/tools/flash_device.sh" \
             "$root/tools/run_test_only.sh" "$root/bin/"*
}

# Puts a 'sed' into the sandbox's bin/ that is the real sed, except that it
# can be told to pause first. The runner's bookkeeping takes a few
# milliseconds; this holds one step of it open long enough for a test to press
# a key right there.
#   install_pausing_sed <sandbox dir>
# When SED_STUB_PAUSE_ON is set and the arguments contain that text, the
# wrapper writes state/sed.pid and waits SED_STUB_PAUSE_SECONDS (default 5)
# before it runs the real sed.
function install_pausing_sed() {
    local root="$1"
    cat > "$root/bin/sed" <<'STUB'
#!/usr/bin/env bash
if [[ -n "${SED_STUB_PAUSE_ON:-}" && "$*" == *"${SED_STUB_PAUSE_ON}"* ]]; then
    echo "$$" > "${STUB_STATE_DIR:?}/sed.pid"
    sleep "${SED_STUB_PAUSE_SECONDS:-5}"
fi
# The real sed: the first one on PATH outside the directory this file is in.
own_dir="$(cd "$(dirname "$0")" && pwd)"
rest=""
IFS=':' read -r -a parts <<< "$PATH"
for part in "${parts[@]}"; do
    [[ -n "$part" && ! "$part" -ef "$own_dir" ]] && rest+="${rest:+:}${part}"
done
PATH="$rest"
exec sed "$@"
STUB
    chmod +x "$root/bin/sed"
}

# Writes a matrix config with two virtual jobs, job_one and job_two.
#   make_two_virtual_jobs_config <path> [extra global_config json]
function make_two_virtual_jobs_config() {
    local path="$1" extra="${2:-}"
    local extra_line="" job
    [[ -n "$extra" ]] && extra_line="    ${extra},"
    {
        printf '{\n  "global_config": {\n%s\n    "test_suite": "dummy_suite"\n  },\n  "jobs": [\n' "$extra_line"
        for job in one two; do
            cat <<EOF
    {
      "job_id": "job_${job}",
      "display_name": "Job ${job}",
      "device_type": "virtual",
      "builds": {
        "pb": {
          "branch": "git_main",
          "target": "aosp_cf_x86_64_only_phone-trunk_staging-userdebug",
          "build_id": "16407304"
        }
      }
    }$([[ "$job" == "one" ]] && echo ",")
EOF
        done
        printf '  ]\n}\n'
    } > "$path"
}

# Writes a one job matrix config.
#   make_config <path> <device_type> [extra global_config json]
function make_config() {
    local path="$1" device_type="$2" extra="${3:-}"
    local extra_line=""
    [[ -n "$extra" ]] && extra_line="    ${extra},"
    cat > "$path" <<EOF
{
  "global_config": {
${extra_line}
    "test_suite": "dummy_suite"
  },
  "jobs": [
    {
      "job_id": "job_one",
      "display_name": "Job One",
      "device_type": "${device_type}",
      "serial_port": "127.0.0.1:6520",
      "builds": {
        "pb": {
          "branch": "git_main",
          "target": "aosp_cf_x86_64_only_phone-trunk_staging-userdebug",
          "build_id": "16407304"
        }
      }
    }
  ]
}
EOF
}
