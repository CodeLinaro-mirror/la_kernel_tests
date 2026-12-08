#!/usr/bin/env bash
# Tests for what run_with_timeout() in common_lib.sh does when a signal arrives
# while its command runs: Ctrl+C, Ctrl+\, Ctrl+Z, SIGTERM and a closed terminal.
#
# The keys are pressed on a real pseudo-terminal, through fixtures/pty_driver.py.
# Sending the signal with 'kill' would not test the same thing. A terminal
# delivers it to every process in the foreground process group at once, and
# the command under 'timeout' is deliberately not in that group, so without
# run_with_timeout passing the signal on the command never hears of it.
#
# Exit codes, deadlines and the stdin redirect are in run_with_timeout_test.sh.

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOOLS_DIR="$(dirname "${TESTS_DIR}")"
LIB="${TOOLS_DIR}/common_lib.sh"
SHUNIT2_PATH="${TOOLS_DIR}/../../../external/shflags/lib/shunit2"

# shellcheck source=fixtures/pty_helpers.sh
source "${TESTS_DIR}/fixtures/pty_helpers.sh"

WORK=""

oneTimeSetUp() {
    local tool
    for tool in python3 timeout setsid; do
        if ! command -v "$tool" > /dev/null 2>&1; then
            echo "FATAL ERROR: ${tool} is required" >&2
            exit 1
        fi
    done
    WORK="$(mktemp -d)"
}

oneTimeTearDown() {
    [[ -n "$WORK" && -d "$WORK" ]] || return 0
    kill_recorded "$WORK"/*.pid
    rm -rf "$WORK"
}

setUp() {
    kill_recorded "$WORK"/*.pid
    rm -rf "${WORK:?}"/*
    write_commands
}

# --- The commands that run under run_with_timeout ----------------------------
#
# Each one leaves its PID in $WORK, so a test can check afterwards that it is
# gone. $WORK reaches them through the environment.
function write_commands() {
    # Starts a child of its own, as most real commands do.
    cat > "${WORK}/child.sh" << 'EOF'
#!/usr/bin/env bash
echo "$$" > "${WORK}/child.pid"
sleep 300 &
echo "$!" > "${WORK}/grandchild.pid"
echo CHILD_READY
wait
EOF
    # Prints a line five times a second, so that a pause can be seen.
    cat > "${WORK}/ticker.sh" << 'EOF'
#!/usr/bin/env bash
echo "$$" > "${WORK}/child.pid"
count=0
while (( count < 1500 )); do
    count=$(( count + 1 ))
    echo "tick ${count}"
    sleep 0.2
done
EOF
    # Ignores SIGINT and SIGTERM, like a test harness that will not stop.
    cat > "${WORK}/stubborn.sh" << 'EOF'
#!/usr/bin/env bash
trap '' INT TERM
echo "$$" > "${WORK}/child.pid"
echo CHILD_READY
while true; do sleep 0.2; done
EOF
    # Notes it down if it ever receives SIGQUIT or SIGHUP.
    cat > "${WORK}/witness.sh" << 'EOF'
#!/usr/bin/env bash
trap 'echo yes > "${WORK}/child_got_quit"' QUIT
trap 'echo yes > "${WORK}/child_got_hup"; exit 0' HUP
echo "$$" > "${WORK}/child.pid"
echo CHILD_READY
while true; do sleep 0.2; done
EOF
    # Starts a process in a session of its own, as atest does with TradeFed.
    cat > "${WORK}/session.sh" << 'EOF'
#!/usr/bin/env bash
echo "$$" > "${WORK}/child.pid"
setsid sleep 300 &
echo "$!" > "${WORK}/session.pid"
echo CHILD_READY
wait
EOF
    # Notes down whether it was started with SIGINT and SIGQUIT ignored. The
    # question is put to a program other than bash, because bash ignores
    # SIGQUIT for itself whatever it was started with.
    cat > "${WORK}/sigstate.sh" << 'EOF'
#!/usr/bin/env bash
python3 -c '
mask = 0
for line in open("/proc/self/status"):
    if line.startswith("SigIgn:"):
        mask = int(line.split()[1], 16)
print("INT=%s QUIT=%s" % ("ignored" if mask & 2 else "default",
                         "ignored" if mask & 4 else "default"))
' > "${WORK}/sigstate"
echo CHILD_READY
sleep 1.5
echo CHILD_DONE
EOF
    # Starts one more process when SIGINT arrives, and ends: a command that
    # tidies up on its way out.
    cat > "${WORK}/late.sh" << 'EOF'
#!/usr/bin/env bash
trap 'sleep 300 & echo "$!" > "${WORK}/late.pid"; exit 0' INT
echo "$$" > "${WORK}/child.pid"
echo CHILD_READY
while true; do sleep 0.2; done
EOF
    # A script that itself uses run_with_timeout.
    cat > "${WORK}/inner.sh" << EOF
#!/usr/bin/env bash
source "${LIB}"
echo "\$\$" > "\${WORK}/inner.pid"
run_with_timeout 60s "\${WORK}/child.sh"
EOF
    chmod +x "${WORK}"/*.sh
}

# Writes $WORK/caller.sh: a script that loads the library and then runs the
# given lines.
function write_caller() {
    {
        printf '#!/usr/bin/env bash\n'
        printf 'source "%s"\n' "$LIB"
        printf 'echo "$$" > "${WORK}/caller.pid"\n'
        printf '%s\n' "$1"
    } > "${WORK}/caller.sh"
}

# Plays steps on a pseudo-terminal (see fixtures/pty_driver.py). What the
# terminal showed ends up in $WORK/transcript.
#   play [--env KEY=VALUE]... -- STEP...
#
# When the steps are done the driver kills whatever is left in the terminal's
# session, so "did the command leave anything running?" has to be asked of the
# driver. Asking afterwards would always be answered with no.
function play() {
    local -a options=()
    local status
    while [[ "$1" != "--" ]]; do
        options+=("$1" "$2")
        shift 2
    done
    shift
    python3 "$PTY_DRIVER" --transcript "${WORK}/transcript" \
        --left-running "${WORK}/left_running" --env "WORK=${WORK}" \
        "${options[@]}" "$@" 2> "${WORK}/driver.err"
    status=$?
    assertEquals "the steps did not play out: $(cat "${WORK}/driver.err")" 0 "$status"
    if (( status == 0 )); then
        assertEquals "still running on the terminal when the steps were done" \
            "" "$(cat "${WORK}/left_running")"
    fi
}

# The steps that start caller.sh and, once it has ended, show its exit status
# as "RC=<n>" right after the prompt. Two lines on purpose: when a command
# dies of SIGINT, an interactive bash drops the rest of that command line.
START='line:bash "$WORK/caller.sh"'
SHOW_STATUS=('expect@15:PROMPT> ' 'line:echo "RC=$?"' 'expect:RC=[0-9]+')

function assert_seen() {
    grep -qE -- "$1" "${WORK}/transcript"
    assertEquals "the terminal should have shown /$1/" 0 $?
}

function assert_not_seen() {
    grep -qE -- "$1" "${WORK}/transcript"
    assertNotEquals "the terminal should not have shown /$1/" 0 $?
}

# assert_gone <name>.pid...: none of these processes is running any more.
function assert_gone() {
    local name status
    local -a files=()
    for name in "$@"; do
        files+=("${WORK}/${name}")
        assertTrue "${name} was never written, so the command did not start" \
            "[[ -s '${WORK}/${name}' ]]"
    done
    all_gone "${files[@]}" 2> "${WORK}/still_running"
    status=$?
    assertEquals "$(cat "${WORK}/still_running")" 0 "$status"
}

# --- Ctrl+C -------------------------------------------------------------------

test_ctrl_c_stops_the_command_and_ends_a_script_without_traps() {
    write_caller 'run_with_timeout 60s "${WORK}/child.sh"
echo "AFTER rc=$?"'
    play -- "$START" 'expect:CHILD_READY' 'key:ctrl-c' "${SHOW_STATUS[@]}"
    assert_seen '> RC=130$'
    # The script died of the signal, as it would with any other command.
    assert_not_seen 'AFTER rc='
    assert_gone child.pid grandchild.pid
    # run_with_timeout itself says nothing. That is left to the caller's hook.
    assert_not_seen '\((run_with_timeout|_rwt_[a-z_]*)\)'
}

test_ctrl_c_works_inside_a_command_substitution() {
    write_caller 'captured=$(run_with_timeout 60s "${WORK}/child.sh")
echo "AFTER rc=$?"'
    play -- "$START" "file@10:${WORK}/grandchild.pid" 'key:ctrl-c' "${SHOW_STATUS[@]}"
    assert_seen '> RC=130$'
    assert_not_seen 'AFTER rc='
    assert_gone child.pid grandchild.pid
}

test_ctrl_c_works_whatever_ifs_is() {
    write_caller 'IFS=$'"'"'\n'"'"'
run_with_timeout 60s "${WORK}/child.sh"
echo "AFTER rc=$?"'
    play -- "$START" 'expect:CHILD_READY' 'key:ctrl-c' "${SHOW_STATUS[@]}"
    assert_seen '> RC=130$'
    assert_gone child.pid grandchild.pid
}

test_ctrl_c_reaches_a_process_in_a_session_of_its_own() {
    write_caller 'run_with_timeout 60s "${WORK}/session.sh"'
    play -- "$START" 'expect:CHILD_READY' 'key:ctrl-c' "${SHOW_STATUS[@]}"
    assert_seen '> RC=130$'
    assert_gone child.pid session.pid
}

test_ctrl_c_reaches_a_script_that_uses_run_with_timeout_itself() {
    write_caller 'run_with_timeout 60s "${WORK}/inner.sh"'
    play -- "$START" 'expect:CHILD_READY' 'key:ctrl-c' "${SHOW_STATUS[@]}"
    assert_seen '> RC=130$'
    assert_gone inner.pid child.pid grandchild.pid
}

test_process_started_after_the_signal_does_not_outlive_the_command() {
    # The command starts it when the signal arrives, so it was not there when
    # the processes to signal were listed. It is in the process group of
    # 'timeout' all the same, and that group is killed when the command ends.
    write_caller 'run_with_timeout 60s "${WORK}/late.sh"'
    play -- "$START" 'expect:CHILD_READY' 'key:ctrl-c' "${SHOW_STATUS[@]}"
    assert_seen '> RC=130$'
    assert_gone child.pid late.pid
}

test_command_that_ignores_ctrl_c_is_killed_after_the_grace_period() {
    write_caller 'run_with_timeout 60s "${WORK}/stubborn.sh"'
    play --env TIMEOUT_KILL_GRACE=1s -- \
        "$START" 'expect:CHILD_READY' 'key:ctrl-c' "${SHOW_STATUS[@]}"
    assert_seen '> RC=130$'
    assert_gone child.pid
}

test_second_ctrl_c_kills_at_once() {
    # With a grace period this long, only the second key can end it in time.
    write_caller 'run_with_timeout 60s "${WORK}/stubborn.sh"'
    play --env TIMEOUT_KILL_GRACE=60s -- \
        "$START" 'expect:CHILD_READY' 'key:ctrl-c' 'sleep:0.6' 'key:ctrl-c' \
        'expect@5:PROMPT> ' 'line:echo "RC=$?"' 'expect:RC=[0-9]+'
    assert_seen '> RC=130$'
    assert_gone child.pid
}

test_signal_repeated_at_once_counts_as_one_key_press() {
    # One key press often arrives twice. RWT_REPEAT_MS decides what "at once"
    # means, and is set so high here that the second key must be a repeat.
    write_caller 'function note() { echo "$1 $2" >> "${WORK}/hook.log"; }
RWT_SIGNAL_HOOK=note
run_with_timeout 60s "${WORK}/stubborn.sh"'
    play --env TIMEOUT_KILL_GRACE=2s --env RWT_REPEAT_MS=60000 -- \
        "$START" 'expect:CHILD_READY' 'key:ctrl-c' 'sleep:0.5' 'key:ctrl-c' "${SHOW_STATUS[@]}"
    assert_seen '> RC=130$'
    assertEquals "the command was stopped once and never killed early" \
        "INT stop" "$(cat "${WORK}/hook.log")"
    assert_gone child.pid
}

test_signal_just_after_the_start_is_not_lost() {
    # The subshell that becomes 'timeout' ignores SIGINT for its first moment,
    # like every command started with '&'. A DEBUG trap makes that moment
    # last a tenth of a second and sends SIGINT to the script meanwhile. The
    # command sleeps for five seconds, so a lost signal shows as a long run.
    write_caller 'set -o functrace
sent=0
trap "echo CALLER_INT" INT
trap '"'"'
if [[ "$BASHPID" != "$$" && "$BASH_COMMAND" == *_rwt_unignore* && ! -e "${WORK}/gap_reached" ]]; then
    : > "${WORK}/gap_reached"
    sleep 0.1
elif [[ "$BASHPID" == "$$" && "$sent" == 0 && "$BASH_COMMAND" == "_rwt_pid=\$!" ]]; then
    sent=1
    kill -s INT "$$"
fi'"'"' DEBUG
started=${EPOCHREALTIME/[.,]/}
run_with_timeout 30s sleep 5
status=$?
trap - DEBUG
ended=${EPOCHREALTIME/[.,]/}
echo "AFTER rc=${status} sent=${sent} ms=$(( (ended - started) / 1000 ))"'
    play -- "$START" 'expect@15:AFTER rc=[0-9]+ sent=[0-9] ms=[0-9]+'
    # If these two fail, run_with_timeout was reworded and the trap above no
    # longer finds its lines. Update the trap; the test proves nothing as is.
    assertTrue "the slow start was never reached" "[[ -e '${WORK}/gap_reached' ]]"
    assert_seen 'AFTER rc=130 sent=1 '
    local took
    took=$(sed -n 's/.*AFTER rc=130 sent=1 ms=\([0-9]*\).*/\1/p' "${WORK}/transcript")
    assertTrue "the command ran on for ${took:-?} ms: the signal was lost" \
        "(( ${took:-99999} < 2500 ))"
}

# --- Ctrl+\ -------------------------------------------------------------------

test_ctrl_backslash_kills_without_passing_sigquit_on() {
    write_caller 'run_with_timeout 60s "${WORK}/witness.sh"
echo "AFTER rc=$?"'
    play -- "$START" 'expect:CHILD_READY' 'key:ctrl-backslash' 'expect@10:AFTER rc=[0-9]+'
    # A bash script that does not trap SIGQUIT ignores it, so it carries on.
    assert_seen 'AFTER rc=131$'
    assert_gone child.pid
    # SIGQUIT would have made the command dump core. It got SIGKILL instead.
    assertFalse "the command received SIGQUIT" "[[ -e '${WORK}/child_got_quit' ]]"
}

test_ctrl_backslash_reaches_a_caller_that_traps_it() {
    write_caller 'trap "echo CALLER_QUIT" QUIT
run_with_timeout 60s "${WORK}/witness.sh"
echo "AFTER rc=$?"'
    play -- "$START" 'expect:CHILD_READY' 'key:ctrl-backslash' 'expect@10:AFTER rc=[0-9]+'
    assert_seen 'AFTER rc=131$'
    assertEquals "the caller's own trap ran once" 1 \
        "$(grep -c '^CALLER_QUIT$' "${WORK}/transcript")"
    assert_gone child.pid
}

# --- Ctrl+Z -------------------------------------------------------------------

test_ctrl_z_freezes_the_command_and_fg_continues_it() {
    write_caller 'run_with_timeout 60s "${WORK}/ticker.sh"'
    play -- "$START" 'expect:tick 3' 'key:ctrl-z' 'expect@5:Stopped' \
        'absent@1.2:tick' 'line:fg' 'expect@5:tick' \
        'key:ctrl-c' "${SHOW_STATUS[@]}"
    assert_seen '> RC=130$'
    assert_gone child.pid
}

# --- SIGTERM and a closed terminal --------------------------------------------

test_sigterm_sent_to_the_script_alone_stops_the_command() {
    write_caller 'run_with_timeout 60s "${WORK}/child.sh"
echo "AFTER rc=$?"'
    play -- "$START" 'expect:CHILD_READY' "signal:TERM:${WORK}/caller.pid" "${SHOW_STATUS[@]}"
    assert_seen '> RC=143$'
    assert_not_seen 'AFTER rc='
    assert_gone child.pid grandchild.pid
}

test_closed_terminal_stops_the_command() {
    # Nothing but run_with_timeout sends SIGHUP to the command: the kernel
    # and the shell only send it to the foreground process group.
    write_caller 'run_with_timeout 60s "${WORK}/witness.sh"'
    play -- "$START" 'expect:CHILD_READY' 'hangup' "file@10:${WORK}/child_got_hup"
    assert_gone child.pid
}

# --- What the caller keeps ----------------------------------------------------

test_hook_is_told_and_cannot_break_anything() {
    # 'set -e' and a hook that fails: neither may end the script.
    write_caller 'set -euo pipefail
function note() { echo "$1 $2" >> "${WORK}/hook.log"; return 1; }
RWT_SIGNAL_HOOK=note
trap "echo CALLER_INT >> \"\${WORK}/hook.log\"" INT
status=0
run_with_timeout 60s "${WORK}/stubborn.sh" || status=$?
echo "AFTER rc=${status}"'
    play --env TIMEOUT_KILL_GRACE=60s -- \
        "$START" 'expect:CHILD_READY' 'key:ctrl-z' 'expect@5:Stopped' 'line:fg' \
        'sleep:0.5' 'key:ctrl-c' 'sleep:0.6' 'key:ctrl-c' 'expect@10:AFTER rc=[0-9]+'
    assert_seen 'AFTER rc=130$'
    assertEquals "what the hook was told, and then the caller's own trap" \
        "TSTP suspend|TSTP resume|INT stop|INT kill|CALLER_INT|" \
        "$(tr '\n' '|' < "${WORK}/hook.log")"
    assert_gone child.pid
}

test_callers_traps_are_put_back() {
    # The second trap spans two lines and ends in the name of a signal, which
    # is what a careless reading of 'trap -p' trips over.
    write_caller 'trap "echo CALLER_INT" INT
trap $'"'"'echo one\necho two SIGQUIT'"'"' TERM
trap "" HUP
trap -p > "${WORK}/traps_before"
run_with_timeout 5s true
trap -p > "${WORK}/traps_after"
run_with_timeout 60s "${WORK}/child.sh"
echo "AFTER rc=$?"
trap -p > "${WORK}/traps_after_signal"'
    play -- "$START" 'expect:CHILD_READY' 'key:ctrl-c' 'expect@10:AFTER rc=[0-9]+'
    assert_seen 'AFTER rc=130$'
    assertEquals "the caller's own trap ran once" 1 \
        "$(grep -c '^CALLER_INT$' "${WORK}/transcript")"
    assertTrue "the traps were listed" "[[ -s '${WORK}/traps_before' ]]"
    assertEquals "traps after a normal call" \
        "$(cat "${WORK}/traps_before")" "$(cat "${WORK}/traps_after")"
    assertEquals "traps after an interrupted call" \
        "$(cat "${WORK}/traps_before")" "$(cat "${WORK}/traps_after_signal")"
    assert_gone child.pid grandchild.pid
}

test_command_starts_with_the_signals_a_foreground_command_has() {
    # A command started with '&' has SIGINT and SIGQUIT ignored. The command
    # must not notice that it was started that way.
    write_caller 'run_with_timeout 10s "${WORK}/sigstate.sh"
echo "AFTER rc=$?"'
    play -- "$START" 'expect@10:AFTER rc=[0-9]+'
    assert_seen 'AFTER rc=0$'
    assertEquals "INT=default QUIT=default" "$(cat "${WORK}/sigstate")"
}

test_signal_the_caller_ignores_stays_ignored() {
    write_caller 'trap "" INT
run_with_timeout 10s "${WORK}/sigstate.sh"
echo "AFTER rc=$?"'
    play -- "$START" 'expect:CHILD_READY' 'key:ctrl-c' 'expect@10:AFTER rc=[0-9]+'
    # Neither the script nor the command was disturbed.
    assert_seen 'CHILD_DONE'
    assert_seen 'AFTER rc=0$'
    assertEquals "INT=ignored QUIT=default" "$(cat "${WORK}/sigstate")"
}

# --- kill_descendants ---------------------------------------------------------

test_kill_descendants_spares_the_caller() {
    write_caller 'sleep 300 &
echo "$!" > "${WORK}/a.pid"
bash -c '"'"'sleep 300 & echo "$!" > "${WORK}/c.pid"; wait'"'"' &
echo "$!" > "${WORK}/b.pid"
sleep 0.3
{ kill_descendants; wait; } 2> /dev/null
echo SURVIVED'
    play -- "$START" 'expect@10:SURVIVED'
    assert_gone a.pid b.pid c.pid
}

# --- Load shunit2 ---
if [[ ! -f "${SHUNIT2_PATH}" ]]; then
    echo "FATAL ERROR: Cannot find required library '$SHUNIT2_PATH'" >&2
    exit 1
fi
# shellcheck source=/dev/null
. "${SHUNIT2_PATH}"
