#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0
#
# Tests for lib/atest_helper_no_test_jars.sh, the file run_test_only.sh hands to
# atest through ATEST_HELPER so that host test jars stay off TradeFed's
# classpath.
#
# Nothing of ours runs that file. atest's launcher, atest_tradefed.sh, sources
# it, does not look at the result, and goes on to start Java. It is tested the
# same way here: through a stand-in launcher whose first lines are those of
# the real one. Sourcing the file straight from a test would hide the
# difference between 'exit' and 'return', and in the real launcher that is the
# difference between a clear message and Java started without a classpath.

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOOLS_DIR="$(dirname "${TESTS_DIR}")"
HELPER="${TOOLS_DIR}/lib/atest_helper_no_test_jars.sh"
SHUNIT2_PATH="${TOOLS_DIR}/../../../external/shflags/lib/shunit2"
# atest's real launcher. Only there in a platform checkout.
REAL_LAUNCHER="${TOOLS_DIR}/../../../tools/asuite/atest/java/atest_tradefed.sh"

WORK=""
LAUNCH_STATUS=""

oneTimeSetUp() {
    WORK="$(mktemp -d)"
}

oneTimeTearDown() {
    [[ -n "$WORK" && -d "$WORK" ]] || return 0
    rm -rf "$WORK"
}

setUp() {
    rm -rf "${WORK:?}"/*
    mkdir -p "${WORK}/bin" "${WORK}/testcases/OtherHostTest" "${WORK}/testcases/SomeHostTest"
    : > "${WORK}/testcases/OtherHostTest/framework.jar"
    : > "${WORK}/testcases/SomeHostTest/SomeHostTest.jar"
    write_launcher
    write_atests_helper
}

# --- Stand-ins ----------------------------------------------------------------

# The launcher. Its first four lines after the shebang are atest_tradefed.sh's
# own (test_stand_in_launcher_starts_like_the_real_one checks that). Like the
# real one, it then takes the classpath from ATEST_HOST_JARS when atest has
# given one. Where the real one goes on to start Java, this one writes down
# what it ended up with.
function write_launcher() {
    cat > "${WORK}/bin/atest_tradefed.sh" << 'EOF'
#!/usr/bin/env bash
if [[ -z "${ATEST_HELPER}" ]]; then
    ATEST_HELPER="$(dirname $0)/atest_script_help.sh"
fi
source $ATEST_HELPER
source_status=$?
if [[ -n "${ATEST_HOST_JARS}" ]]; then
    TF_PATH=${ATEST_HOST_JARS}
fi
{
    echo "status of source: ${source_status}"
    echo "classpath: ${TF_PATH-<unset>}"
    echo "java: ${TF_JAVA-<unset>}"
    echo "in the launcher: ${ANDROID_HOST_OUT_TESTCASES-<unset>}"
    echo "in a child: $(env | grep '^ANDROID_HOST_OUT_TESTCASES=' || echo '<unset>')"
    echo "declared: ${DECLARED_BY_ATEST[*]-<unset>}"
    echo "left behind: $( { compgen -v; compgen -A function; } | grep '^_ah_' | tr '\n' ' ')"
    echo "arguments: $(printf '%s|' "$@")"
} > "${RESULT_FILE}"
EOF
    chmod +x "${WORK}/bin/atest_tradefed.sh"
}

# atest's own helper, as far as it matters here: it sets a few things, one of
# them with 'declare', and it adds every host test jar by the rule
# atest_script_help.sh has.
function write_atests_helper() {
    cat > "${WORK}/bin/atest_script_help.sh" << 'EOF'
TF_JAVA="java"
declare -a DECLARED_BY_ATEST=(one two)
TF_PATH="/host/out/tradefed/*"
if [ -z "${ATEST_HOST_JARS}" ] && [ -n "${ANDROID_HOST_OUT_TESTCASES}" ]; then
    for folder in ${ANDROID_HOST_OUT_TESTCASES}/*; do
        for entry in "$folder"/*; do
            if [[ "$entry" = *".jar"* ]]; then
                TF_PATH=${TF_PATH}:$entry
            fi
        done
    done
fi
EOF
}

# Starts the stand-in launcher the way atest starts the real one: found on
# PATH, with TradeFed's arguments. Afterwards its status is in LAUNCH_STATUS,
# what it printed in $WORK/output, and what it ended up with in $WORK/result.
# That last file is missing when the launcher never got to its last line.
#   launch [NAME=VALUE]... [-- ARGUMENT...]
# ATEST_HELPER is the file under test, unless a NAME=VALUE says otherwise.
function launch() {
    local -a settings=()
    while (( $# > 0 )) && [[ "$1" != "--" ]]; do
        settings+=("$1")
        shift
    done
    if (( $# > 0 )); then
        shift
    fi
    env -u ANDROID_HOST_OUT_TESTCASES -u ATEST_HOST_JARS \
        PATH="${WORK}/bin:${PATH}" RESULT_FILE="${WORK}/result" ATEST_HELPER="${HELPER}" \
        "${settings[@]}" atest_tradefed.sh "$@" > "${WORK}/output" 2>&1
    LAUNCH_STATUS=$?
}

# result KEY: what the stand-in launcher wrote down under KEY.
function result() {
    sed -n "s/^${1}: //p" "${WORK}/result" 2> /dev/null
}

# --- The stand-ins themselves -------------------------------------------------

test_control_atests_own_helper_puts_test_jars_on_the_classpath() {
    # Without this, the cases below would prove nothing. An empty ATEST_HELPER
    # makes the launcher use its own helper, as the real one does.
    local jars="${WORK}/testcases"
    launch ATEST_HELPER= ANDROID_HOST_OUT_TESTCASES="${jars}"
    assertEquals "the launcher got to its last line" 0 "$LAUNCH_STATUS"
    assertEquals "the classpath atest's own helper makes" \
        "/host/out/tradefed/*:${jars}/OtherHostTest/framework.jar:\
${jars}/SomeHostTest/SomeHostTest.jar" \
        "$(result classpath)"
}

test_stand_in_launcher_starts_like_the_real_one() {
    # If this fails, atest has changed how its launcher loads the helper. Check
    # first that ATEST_HELPER still does what run_test_only.sh relies on, then
    # bring write_launcher() in line. Until then the cases here prove nothing.
    if [[ ! -f "$REAL_LAUNCHER" ]]; then
        # Not a platform checkout: there is no launcher to compare with.
        startSkipping
        assertTrue "needs atest's launcher from a platform checkout" true
        return 0
    fi
    local pattern='/^if \[\[ -z "\${ATEST_HELPER}" \]\]; then$/,/^source \$ATEST_HELPER$/p'
    local stand_in real
    stand_in=$(sed -n "$pattern" "${WORK}/bin/atest_tradefed.sh")
    real=$(sed -n "$pattern" "$REAL_LAUNCHER" 2> /dev/null)
    assertEquals "the four lines that load the helper are in the stand-in" 4 \
        "$(printf '%s\n' "$stand_in" | wc -l | tr -d ' ')"
    assertEquals "atest_tradefed.sh loads its helper the way the stand-in does" \
        "$stand_in" "$real"
}

# --- What the helper is for ---------------------------------------------------

test_no_test_jar_reaches_the_classpath() {
    launch ANDROID_HOST_OUT_TESTCASES="${WORK}/testcases"
    assertEquals "the launcher got to its last line" 0 "$LAUNCH_STATUS"
    assertEquals "the classpath" "/host/out/tradefed/*" "$(result classpath)"
    assertEquals "what else atest's helper sets is still there" "java" "$(result java)"
    assertEquals "the status atest's helper ended with is handed back" \
        0 "$(result 'status of source')"
}

test_tradefed_still_gets_the_variable() {
    launch ANDROID_HOST_OUT_TESTCASES="${WORK}/testcases"
    assertEquals "the variable in the launcher" "${WORK}/testcases" "$(result 'in the launcher')"
    # After 'unset', a plain assignment would stay in the launcher. TradeFed is
    # a child of it and would never see the variable.
    assertEquals "the variable in a child of the launcher" \
        "ANDROID_HOST_OUT_TESTCASES=${WORK}/testcases" "$(result 'in a child')"
}

test_variable_that_is_set_but_empty_stays_that_way() {
    launch ANDROID_HOST_OUT_TESTCASES=
    assertEquals "the launcher got to its last line" 0 "$LAUNCH_STATUS"
    assertEquals "the variable in the launcher" "" "$(result 'in the launcher')"
    assertEquals "the variable in a child of the launcher" \
        "ANDROID_HOST_OUT_TESTCASES=" "$(result 'in a child')"
}

test_variable_that_is_not_set_stays_that_way() {
    launch
    assertEquals "the launcher got to its last line" 0 "$LAUNCH_STATUS"
    assertEquals "the classpath" "/host/out/tradefed/*" "$(result classpath)"
    assertEquals "the variable in the launcher" "<unset>" "$(result 'in the launcher')"
    assertEquals "the variable in a child of the launcher" "<unset>" "$(result 'in a child')"
}

test_classpath_that_atest_gives_itself_is_left_alone() {
    # In its default mode atest gives the classpath in ATEST_HOST_JARS, and
    # its launcher takes it from there once the helper has been sourced. The
    # helper must not get in the way of that: the variable has to come through.
    launch ANDROID_HOST_OUT_TESTCASES="${WORK}/testcases" ATEST_HOST_JARS='/list/from/atest/*'
    assertEquals "the launcher got to its last line" 0 "$LAUNCH_STATUS"
    assertEquals "the classpath" "/list/from/atest/*" "$(result classpath)"
    assertEquals "the variable in a child of the launcher" \
        "ANDROID_HOST_OUT_TESTCASES=${WORK}/testcases" "$(result 'in a child')"
}

# --- What the helper must leave alone ------------------------------------------

test_nothing_of_the_launchers_is_touched() {
    launch ANDROID_HOST_OUT_TESTCASES="${WORK}/testcases" -- \
        template/atest_device_test_base --serial "serial 1" --
    assertEquals "TradeFed's arguments" \
        "template/atest_device_test_base|--serial|serial 1|--|" "$(result arguments)"
    assertEquals "what the helper left behind" "" "$(result 'left behind')"
}

test_what_atests_helper_declares_reaches_the_launcher() {
    # Sourced inside a function, a 'declare' in atest's helper would stay in
    # that function. The real helper has none today, and is free to get one.
    launch ANDROID_HOST_OUT_TESTCASES="${WORK}/testcases"
    assertEquals "what atest's helper set with 'declare'" "one two" "$(result declared)"
}

test_status_of_atests_helper_does_not_end_the_launcher() {
    # A helper whose last line is '[ test ] && command' ends with status 1 when
    # the test is false. The launcher does not look at that and carries on. It
    # has to carry on with this file as well, with everything put back.
    echo '[ -n "${A_SETTING_NOBODY_MADE}" ] && TF_EXTRA="x"' >> "${WORK}/bin/atest_script_help.sh"
    launch ANDROID_HOST_OUT_TESTCASES="${WORK}/testcases"
    assertEquals "the launcher got to its last line" 0 "$LAUNCH_STATUS"
    assertEquals "the status atest's helper ended with is handed back" \
        1 "$(result 'status of source')"
    assertEquals "the classpath" "/host/out/tradefed/*" "$(result classpath)"
    assertEquals "the variable in a child of the launcher" \
        "ANDROID_HOST_OUT_TESTCASES=${WORK}/testcases" "$(result 'in a child')"
    assertEquals "what the helper left behind" "" "$(result 'left behind')"
}

# --- When atest's own helper is not there --------------------------------------

test_missing_helper_of_atest_ends_the_launcher_with_a_message() {
    rm "${WORK}/bin/atest_script_help.sh"
    launch ANDROID_HOST_OUT_TESTCASES="${WORK}/testcases"
    assertEquals "the status the launcher ended with" 1 "$LAUNCH_STATUS"
    # After a 'return' the launcher would have carried on to start Java.
    assertFalse "the launcher carried on after the helper had failed" "[[ -e '${WORK}/result' ]]"
    grep -qF "${WORK}/bin/atest_script_help.sh" "${WORK}/output"
    assertEquals "the message names the file that is missing: $(cat "${WORK}/output")" 0 $?
    grep -q 'atest_helper_no_test_jars\.sh' "${WORK}/output"
    assertEquals "the message names the file it comes from" 0 $?
    grep -q 'run_test_only\.sh' "${WORK}/output"
    assertEquals "the message names the script that set ATEST_HELPER" 0 $?
    grep -q 'docs/troubleshooting\.md' "${WORK}/output"
    assertEquals "the message says where to read more" 0 $?
}

# --- Load shunit2 ---
if [[ ! -f "${SHUNIT2_PATH}" ]]; then
    echo "FATAL ERROR: Cannot find required library '$SHUNIT2_PATH'" >&2
    exit 1
fi
# shellcheck source=/dev/null
. "${SHUNIT2_PATH}"
