#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0
#
# Regression tests for run_test_only.sh: how it starts TradeFed, and what it
# hands to atest when the tests run through atest.

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
readonly TOOLS_DIR="$(dirname "${SCRIPT_DIR}")"
readonly RUN_TEST_ONLY="${TOOLS_DIR}/run_test_only.sh"
readonly SHUNIT2_PATH="${TOOLS_DIR}/../../../external/shflags/lib/shunit2"

TEST_TEMP_DIR=""
ORIGINAL_PATH=""

oneTimeSetUp() {
    ORIGINAL_PATH="${PATH}"
    TEST_TEMP_DIR="$(mktemp -d -t run_test_only_test_XXXXXX)"
}

oneTimeTearDown() {
    if [[ -n "${TEST_TEMP_DIR}" && -d "${TEST_TEMP_DIR}" ]]; then
        rm -rf "${TEST_TEMP_DIR}"
    fi
    PATH="${ORIGINAL_PATH}"
    unset TEST_TEMP_DIR
}

setUp() {
    PATH="${ORIGINAL_PATH}"
    CASE_DIR="$(mktemp -d "${TEST_TEMP_DIR}/case_XXXXXX")"
    MOCK_BIN="${CASE_DIR}/bin"
    MOCK_REPO="${CASE_DIR}/repo"
    MOCK_TEST_DIR="${CASE_DIR}/test_dir"
    MOCK_LOG_DIR="${CASE_DIR}/logs"
    RECORD_DIR="${CASE_DIR}/recorded"
    mkdir -p "${MOCK_BIN}" "${MOCK_REPO}/.repo" "${MOCK_TEST_DIR}" \
        "${MOCK_LOG_DIR}" "${RECORD_DIR}"

    cat > "${MOCK_BIN}/adb" <<'EOF'
#!/usr/bin/env bash
case "$*" in
    *"getprop ro.product.board"*) echo "cutf" ;;
    *"getprop ro.product.cpu.abi"*) echo "x86_64" ;;
    *"getprop ro.product.product.name"*) echo "aosp_cf_x86_64_only_phone" ;;
    *"getprop ro.build.type"*) echo "userdebug" ;;
    *"cmd wifi status"*) echo "Wifi is connected" ;;
    *) exit 0 ;;
esac
EOF
    chmod +x "${MOCK_BIN}/adb"

    cat > "${MOCK_BIN}/repo" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "list" ]]; then
    if [[ -d .repo ]]; then
        printf '%s\n' "${FAKE_REPO_LIST:-}"
        exit 0
    fi
    echo "error: not a repo workspace" >&2
    exit 1
fi
exit 0
EOF
    chmod +x "${MOCK_BIN}/repo"
}

tearDown() {
    PATH="${ORIGINAL_PATH}"
    unset CASE_DIR MOCK_BIN MOCK_REPO MOCK_TEST_DIR MOCK_LOG_DIR RECORD_DIR
}

# Creates a fake TradeFed binary that records its environment and argv, then
# writes a passing invocation_summary.txt so run_test_only.sh can exit 0.
_create_fake_tradefed() {
    local target_path="$1"
    mkdir -p "$(dirname "${target_path}")"
    cat > "${target_path}" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${IGNORE_JAVA_VERSION_ERROR:-}" > "${RECORD_DIR}/ignore_java_env"
printf '%s\n' "${JAVA_HOME:-}" > "${RECORD_DIR}/java_home_env"
printf '%s\n' "$@" > "${RECORD_DIR}/argv"
mkdir -p "${MOCK_TEST_DIR}/results/latest"
cat > "${MOCK_TEST_DIR}/results/latest/invocation_summary.txt" <<'SUMMARY'
Total Tests       : 1
PASSED            : 1
FAILED            : 0
SUMMARY
exit 0
EOF
    chmod +x "${target_path}"
}

_assert_tradefed_invocation() {
    local label="$1"
    local expected_java_home="$2"
    local expected_arg1="$3"
    local expected_arg2="$4"

    assertTrue "${label}: tradefed argv should be recorded" "[[ -f '${RECORD_DIR}/argv' ]]" || return
    assertEquals "${label}: IGNORE_JAVA_VERSION_ERROR must be set in env" \
        "y" "$(cat "${RECORD_DIR}/ignore_java_env")"
    if [[ -n "${expected_java_home}" ]]; then
        assertEquals "${label}: JAVA_HOME should match expected JDK path" \
            "${expected_java_home}" "$(cat "${RECORD_DIR}/java_home_env")"
    fi
    assertEquals "${label}: first TradeFed arg should be '${expected_arg1}'" \
        "${expected_arg1}" "$(sed -n '1p' "${RECORD_DIR}/argv")"
    assertEquals "${label}: second TradeFed arg should be '${expected_arg2}'" \
        "${expected_arg2}" "$(sed -n '2p' "${RECORD_DIR}/argv")"
    assertFalse "${label}: IGNORE_JAVA_VERSION_ERROR=y must not be passed as CLI arg" \
        "grep -qx 'IGNORE_JAVA_VERSION_ERROR=y' '${RECORD_DIR}/argv'"
}

test_platform_prebuilt_tradefed_env_var_placement() {
    local prebuilt_tf="${MOCK_REPO}/tools/tradefederation/prebuilts/filegroups/tradefed/tradefed.sh"
    _create_fake_tradefed "${prebuilt_tf}"

    local output
    output=$(
        cd "${MOCK_REPO}" &&
        unset ANDROID_HOST_OUT IGNORE_JAVA_VERSION_ERROR JAVA_HOME &&
        PATH="${MOCK_BIN}:${ORIGINAL_PATH}" \
        FAKE_REPO_LIST="build/make : platform/build" \
        RECORD_DIR="${RECORD_DIR}" \
        MOCK_TEST_DIR="${MOCK_TEST_DIR}" \
        "${RUN_TEST_ONLY}" -s FAKE_SERIAL_0001 -t selftests \
            -td "${MOCK_TEST_DIR}" -tl "${MOCK_LOG_DIR}" \
            --no-force-wifi-connection 2>&1
    )
    local rc=$?
    assertEquals "run_test_only.sh should succeed with prebuilt tradefed.sh (${output})" 0 "${rc}"
    _assert_tradefed_invocation "platform prebuilt" "prebuilts/jdk/jdk21/linux-x86" \
        "run" "commandAndExit"
}

test_explicit_tradefed_in_platform_tree_env_var_placement() {
    local custom_tf="${CASE_DIR}/custom_tf/tradefed.sh"
    _create_fake_tradefed "${custom_tf}"

    local output
    output=$(
        cd "${MOCK_REPO}" &&
        unset ANDROID_HOST_OUT IGNORE_JAVA_VERSION_ERROR JAVA_HOME &&
        PATH="${MOCK_BIN}:${ORIGINAL_PATH}" \
        FAKE_REPO_LIST="build/make : platform/build" \
        RECORD_DIR="${RECORD_DIR}" \
        MOCK_TEST_DIR="${MOCK_TEST_DIR}" \
        "${RUN_TEST_ONLY}" -s FAKE_SERIAL_0001 -t selftests \
            -td "${MOCK_TEST_DIR}" -tl "${MOCK_LOG_DIR}" \
            -tf "${custom_tf}" --no-force-wifi-connection 2>&1
    )
    local rc=$?
    assertEquals "run_test_only.sh should succeed with -tf in platform tree (${output})" 0 "${rc}"
    _assert_tradefed_invocation "platform -tf" "prebuilts/jdk/jdk21/linux-x86" \
        "run" "commandAndExit"
}

test_explicit_tradefed_in_kernel_tree_env_var_placement() {
    local custom_tf="${CASE_DIR}/custom_tf/tradefed.sh"
    _create_fake_tradefed "${custom_tf}"

    local output
    output=$(
        cd "${MOCK_REPO}" &&
        unset ANDROID_HOST_OUT IGNORE_JAVA_VERSION_ERROR JAVA_HOME &&
        PATH="${MOCK_BIN}:${ORIGINAL_PATH}" \
        FAKE_REPO_LIST="kernel/common : kernel/common" \
        RECORD_DIR="${RECORD_DIR}" \
        MOCK_TEST_DIR="${MOCK_TEST_DIR}" \
        "${RUN_TEST_ONLY}" -s FAKE_SERIAL_0001 -t selftests \
            -td "${MOCK_TEST_DIR}" -tl "${MOCK_LOG_DIR}" \
            -tf "${custom_tf}" --no-force-wifi-connection 2>&1
    )
    local rc=$?
    assertEquals "run_test_only.sh should succeed with -tf in kernel tree (${output})" 0 "${rc}"
    _assert_tradefed_invocation "kernel -tf" "prebuilts/jdk/jdk11/linux-x86" \
        "run" "commandAndExit"
}

test_xts_tradefed_env_var_placement() {
    mkdir -p "${MOCK_TEST_DIR}/testcases"
    _create_fake_tradefed "${MOCK_TEST_DIR}/cts-tradefed"

    local output
    output=$(
        cd "${MOCK_REPO}" &&
        unset ANDROID_HOST_OUT IGNORE_JAVA_VERSION_ERROR JAVA_HOME &&
        PATH="${MOCK_BIN}:${ORIGINAL_PATH}" \
        FAKE_REPO_LIST="build/make : platform/build" \
        RECORD_DIR="${RECORD_DIR}" \
        MOCK_TEST_DIR="${MOCK_TEST_DIR}" \
        "${RUN_TEST_ONLY}" -s FAKE_SERIAL_0001 -t CtsSampleTestCases \
            -td "${MOCK_TEST_DIR}" -tl "${MOCK_LOG_DIR}" \
            --no-force-wifi-connection 2>&1
    )
    local rc=$?
    assertEquals "run_test_only.sh should succeed with xts-tradefed (${output})" 0 "${rc}"
    _assert_tradefed_invocation "xts-tradefed" "" "run" "commandAndExit"
}

# --- The atest path -----------------------------------------------------------
#
# Without -td, in a platform checkout, run_test_only.sh runs the tests through
# atest. These cases cover what it hands to atest so that host test jars stay
# off TradeFed's classpath: should_set_atest_helper() in run_test_only.sh.
# What the file that is handed over does is covered by atest_helper_test.sh.

readonly ATEST_HELPER_FILE="${TOOLS_DIR}/lib/atest_helper_no_test_jars.sh"

# The script to run. _prepare_atest_path sets it to run_test_only.sh in the
# source tree, and a case that needs a copy of it elsewhere changes it before
# it calls _run_atest_path.
SCRIPT_UNDER_TEST=""
# What the script printed and the status it ended with.
RUN_OUTPUT=""
RUN_STATUS=""

# A stand-in atest. It records its arguments and the variables that decide how
# TradeFed's classpath is put together.
_create_fake_atest() {
    cat > "${MOCK_BIN}/atest" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "${RECORD_DIR}/atest_argv"
{
    echo "ATEST_HELPER=${ATEST_HELPER-<unset>}"
    echo "ATEST_HOST_JARS=${ATEST_HOST_JARS-<unset>}"
    echo "USE_RBE=${USE_RBE-<unset>}"
} > "${RECORD_DIR}/atest_env"
exit 0
EOF
    chmod +x "${MOCK_BIN}/atest"
}

# A stand-in for atest's TradeFed launcher, with or without the lines that
# read ATEST_HELPER.
#   _create_fake_launcher with_hook|without_hook
_create_fake_launcher() {
    if [[ "$1" == "with_hook" ]]; then
        cat > "${MOCK_BIN}/atest_tradefed.sh" <<'EOF'
#!/usr/bin/env bash
if [[ -z "${ATEST_HELPER}" ]]; then
    ATEST_HELPER="$(dirname $0)/atest_script_help.sh"
fi
source $ATEST_HELPER
EOF
    else
        cat > "${MOCK_BIN}/atest_tradefed.sh" <<'EOF'
#!/usr/bin/env bash
source "$(dirname $0)/script_help.sh"
EOF
    fi
    chmod +x "${MOCK_BIN}/atest_tradefed.sh"
}

# A stand-in for build/envsetup.sh. run_test_only.sh sources it and calls
# 'lunch' when the shell it was started from has no build environment for the
# product of the device.
_create_fake_envsetup() {
    mkdir -p "${MOCK_REPO}/build" "${CASE_DIR}/host_out"
    cat > "${MOCK_REPO}/build/envsetup.sh" <<'EOF'
lunch() {
    export TARGET_PRODUCT="${1%%-*}" TARGET_BUILD_VARIANT="${1##*-}"
    export ANDROID_HOST_OUT="${MOCK_HOST_OUT}" ANDROID_PRODUCT_OUT="${MOCK_HOST_OUT}/product"
    echo "stand-in lunch: $1"
}
EOF
}

# Everything a case for the atest path starts from: a stand-in atest, a
# launcher that has the hook, as atest's own has, and a build environment that
# can be set up.
_prepare_atest_path() {
    _create_fake_atest
    _create_fake_launcher with_hook
    _create_fake_envsetup
    SCRIPT_UNDER_TEST="${RUN_TEST_ONLY}"
    RUN_OUTPUT=""
    RUN_STATUS=""
}

# Runs run_test_only.sh so that it takes the atest path.
#   _run_atest_path [NAME=VALUE]... [-- ARGUMENT...]
# The NAME=VALUE pairs are added to the environment, where a PATH=... takes the
# place of the usual one, and the arguments to the command line.
#
# The variables of a build environment are cleared first, and so are the ones
# that decide the classpath. With them left in, the outcome would depend on the
# shell the tests were started from: one that is set up for another product
# makes the script call 'lunch' on the stand-in repository, and one that has
# ATEST_HELPER set changes the very thing these cases are about.
_run_atest_path() {
    local -a settings=()
    while (( $# > 0 )) && [[ "$1" != "--" ]]; do
        settings+=("$1")
        shift
    done
    if (( $# > 0 )); then
        shift
    fi
    RUN_OUTPUT=$(
        cd "${MOCK_REPO}" &&
        env -u TARGET_PRODUCT -u TARGET_BUILD_VARIANT -u ANDROID_BUILD_TOP \
            -u ANDROID_HOST_OUT -u ANDROID_PRODUCT_OUT \
            -u ATEST_HELPER -u ATEST_HOST_JARS -u USE_RBE -u RBE_ENABLED \
            PATH="${MOCK_BIN}:${ORIGINAL_PATH}" \
            FAKE_REPO_LIST="build/make : platform/build" \
            RECORD_DIR="${RECORD_DIR}" \
            MOCK_HOST_OUT="${CASE_DIR}/host_out" \
            "${settings[@]}" \
            "${SCRIPT_UNDER_TEST}" -s FAKE_SERIAL_0001 -t some_test \
            --no-force-wifi-connection "$@" 2>&1
    )
    RUN_STATUS=$?
}

# _atest_saw NAME: the value NAME had in the stand-in atest, or "<unset>".
_atest_saw() {
    sed -n "s/^${1}=//p" "${RECORD_DIR}/atest_env" 2> /dev/null
}

_assert_atest_ran() {
    assertEquals "run_test_only.sh should succeed (${RUN_OUTPUT})" 0 "${RUN_STATUS}"
    assertTrue "atest should have been started (${RUN_OUTPUT})" \
        "[[ -f '${RECORD_DIR}/atest_env' ]]"
}

_assert_printed() {
    [[ "${RUN_OUTPUT}" == *"$1"* ]]
    assertEquals "should have printed '$1' (${RUN_OUTPUT})" 0 $?
}

_assert_not_printed() {
    [[ "${RUN_OUTPUT}" != *"$1"* ]]
    assertEquals "should not have printed '$1' (${RUN_OUTPUT})" 0 $?
}

# ORIGINAL_PATH without the directories that hold an atest_tradefed.sh. A
# shell set up by 'lunch' has one once atest has run.
_path_without_a_launcher() {
    local part rest=""
    local -a parts=()
    IFS=':' read -r -a parts <<< "${ORIGINAL_PATH}"
    for part in "${parts[@]}"; do
        if [[ -n "$part" && ! -e "${part}/atest_tradefed.sh" ]]; then
            rest+="${rest:+:}${part}"
        fi
    done
    printf '%s' "$rest"
}

# Copies run_test_only.sh and what it loads to <dir>/tools, so that a case can
# take a file away, or have the script somewhere unusual, without touching the
# source tree.
_copy_tools_to() {
    mkdir -p "$1/tools/lib"
    cp "${TOOLS_DIR}/run_test_only.sh" "${TOOLS_DIR}/common_lib.sh" "$1/tools/"
    cp "${ATEST_HELPER_FILE}" "$1/tools/lib/"
}

test_atest_is_given_the_helper() {
    local quoted
    _prepare_atest_path
    _run_atest_path
    _assert_atest_ran
    assertEquals "ATEST_HELPER as atest saw it" "${ATEST_HELPER_FILE}" "$(_atest_saw ATEST_HELPER)"
    assertEquals "ATEST_HOST_JARS as atest saw it" "<unset>" "$(_atest_saw ATEST_HOST_JARS)"
    assertEquals "USE_RBE as atest saw it" "false" "$(_atest_saw USE_RBE)"
    assertEquals "the arguments of atest are what they were" \
        "some_test|-s|FAKE_SERIAL_0001|--|" "$(tr '\n' '|' < "${RECORD_DIR}/atest_argv")"
    # The user is told what was done and how to have it otherwise.
    _assert_printed \
        "Keeping host test jars off TradeFed's classpath: ATEST_HELPER=${ATEST_HELPER_FILE}."
    _assert_printed "start the run with 'ATEST_HELPER=' (the empty value)"
    _assert_not_printed "does not read ATEST_HELPER"
    # The logged command can be pasted to repeat the run.
    printf -v quoted '%q' "${ATEST_HELPER_FILE}"
    _assert_printed "Running the test with ATest: ATEST_HELPER=${quoted} \
USE_RBE=false RBE_ENABLED=false atest some_test -s FAKE_SERIAL_0001"
}

test_atest_helper_of_the_caller_is_passed_on_unchanged() {
    _prepare_atest_path
    _run_atest_path ATEST_HELPER=/set/by/the/caller.sh
    _assert_atest_ran
    assertEquals "ATEST_HELPER as atest saw it" "/set/by/the/caller.sh" "$(_atest_saw ATEST_HELPER)"
    _assert_printed \
        "ATEST_HELPER is already set by the caller (/set/by/the/caller.sh). Leaving it as it is."
    _assert_not_printed "Keeping host test jars off"
    _assert_printed "Running the test with ATest: USE_RBE=false RBE_ENABLED=false atest some_test"
}

test_empty_atest_helper_switches_the_helper_off() {
    # This is the documented way to get atest's own behaviour back.
    _prepare_atest_path
    _run_atest_path ATEST_HELPER=
    _assert_atest_ran
    # Set and empty, which is not the same as "<unset>".
    assertEquals "ATEST_HELPER as atest saw it" "" "$(_atest_saw ATEST_HELPER)"
    _assert_printed "ATEST_HELPER is set to the empty value by the caller"
    _assert_printed "host test jars stay on TradeFed's classpath"
    _assert_printed "troubleshooting.md, section 10"
    _assert_not_printed "Keeping host test jars off"
}

test_atest_host_jars_of_the_caller_is_passed_on_next_to_the_helper() {
    _prepare_atest_path
    _run_atest_path ATEST_HOST_JARS='/list/of/the/caller/*'
    _assert_atest_ran
    assertEquals "ATEST_HELPER as atest saw it" "${ATEST_HELPER_FILE}" "$(_atest_saw ATEST_HELPER)"
    assertEquals "ATEST_HOST_JARS as atest saw it" \
        '/list/of/the/caller/*' "$(_atest_saw ATEST_HOST_JARS)"
    _assert_printed \
        "ATEST_HOST_JARS is set by the caller. atest takes TradeFed's classpath from it."
}

test_use_rbe_does_not_drop_the_helper() {
    local quoted
    _prepare_atest_path
    _run_atest_path -- --use-rbe
    _assert_atest_ran
    assertEquals "ATEST_HELPER as atest saw it" "${ATEST_HELPER_FILE}" "$(_atest_saw ATEST_HELPER)"
    assertEquals "USE_RBE as atest saw it" "<unset>" "$(_atest_saw USE_RBE)"
    # One space between the setting and the command, as in every other case.
    printf -v quoted '%q' "${ATEST_HELPER_FILE}"
    _assert_printed "Running the test with ATest: ATEST_HELPER=${quoted} atest some_test -s"
}

test_helper_is_given_before_atest_has_built_its_launcher() {
    # atest builds atest_tradefed.sh itself. With a new out/ there is none yet
    # when run_test_only.sh starts atest, and the helper has to be given all
    # the same: a check of the launcher beforehand would skip the first run.
    _prepare_atest_path
    rm "${MOCK_BIN}/atest_tradefed.sh"
    _run_atest_path PATH="${MOCK_BIN}:$(_path_without_a_launcher)"
    _assert_atest_ran
    assertEquals "ATEST_HELPER as atest saw it" "${ATEST_HELPER_FILE}" "$(_atest_saw ATEST_HELPER)"
    _assert_printed "Keeping host test jars off TradeFed's classpath"
    _assert_not_printed "does not read ATEST_HELPER"
}

test_launcher_without_the_hook_gets_the_helper_and_a_warning() {
    # Such a launcher ignores the variable, so setting it does no harm. The
    # user is told that it will not help either.
    _prepare_atest_path
    _create_fake_launcher without_hook
    _run_atest_path
    _assert_atest_ran
    assertEquals "ATEST_HELPER as atest saw it" "${ATEST_HELPER_FILE}" "$(_atest_saw ATEST_HELPER)"
    _assert_printed \
        "${MOCK_BIN}/atest_tradefed.sh does not read ATEST_HELPER, so the setting has no effect"
    _assert_printed "troubleshooting.md, section 10"
}

test_helper_file_that_is_missing_is_reported_and_nothing_is_set() {
    # Pointing atest at a file that is not there would end TradeFed's launcher.
    _prepare_atest_path
    _copy_tools_to "${CASE_DIR}/copy"
    rm "${CASE_DIR}/copy/tools/lib/atest_helper_no_test_jars.sh"
    SCRIPT_UNDER_TEST="${CASE_DIR}/copy/tools/run_test_only.sh"
    _run_atest_path
    _assert_atest_ran
    assertEquals "ATEST_HELPER as atest saw it" "<unset>" "$(_atest_saw ATEST_HELPER)"
    _assert_printed "Cannot keep host test jars off TradeFed's classpath with \
${CASE_DIR}/copy/tools/lib/atest_helper_no_test_jars.sh: the file cannot be read."
    _assert_printed "troubleshooting.md, section 10"
    _assert_printed "Running the test with ATest: USE_RBE=false RBE_ENABLED=false atest some_test"
}

test_helper_path_with_a_space_is_reported_and_nothing_is_set() {
    # atest's launcher sources the file without quotes around its name.
    _prepare_atest_path
    _copy_tools_to "${CASE_DIR}/a copy"
    SCRIPT_UNDER_TEST="${CASE_DIR}/a copy/tools/run_test_only.sh"
    _run_atest_path
    _assert_atest_ran
    assertEquals "ATEST_HELPER as atest saw it" "<unset>" "$(_atest_saw ATEST_HELPER)"
    _assert_printed "its path has a space or one of * ? [ in it, which atest cannot handle."
    _assert_printed "troubleshooting.md, section 10"
}

test_helper_path_with_a_pattern_character_is_reported_and_nothing_is_set() {
    # Without quotes around the name, the shell takes * ? and [ in it for a
    # pattern to match file names with.
    local character
    for character in '*' '?' '['; do
        _prepare_atest_path
        rm -f "${RECORD_DIR}/atest_env"
        _copy_tools_to "${CASE_DIR}/a${character}copy"
        SCRIPT_UNDER_TEST="${CASE_DIR}/a${character}copy/tools/run_test_only.sh"
        _run_atest_path
        _assert_atest_ran
        assertEquals "ATEST_HELPER as atest saw it, with ${character} in the path" \
            "<unset>" "$(_atest_saw ATEST_HELPER)"
        _assert_printed "its path has a space or one of * ? [ in it, which atest cannot handle."
    done
}

test_helper_path_with_other_special_characters_is_quoted() {
    # The command is put together as text and then run. Without quoting, the
    # quote in this path would never be closed and the & would cut the command
    # in two.
    local quoted
    local copy="${CASE_DIR}/a'b&c"
    _prepare_atest_path
    _copy_tools_to "${copy}"
    SCRIPT_UNDER_TEST="${copy}/tools/run_test_only.sh"
    _run_atest_path
    _assert_atest_ran
    assertEquals "ATEST_HELPER as atest saw it" \
        "${copy}/tools/lib/atest_helper_no_test_jars.sh" "$(_atest_saw ATEST_HELPER)"
    printf -v quoted '%q' "${copy}/tools/lib/atest_helper_no_test_jars.sh"
    _assert_printed "Running the test with ATest: ATEST_HELPER=${quoted} USE_RBE=false"
}

suite() {
    :
}

if [[ ! -f "${SHUNIT2_PATH}" ]]; then
    echo "FATAL ERROR: Cannot find required library '${SHUNIT2_PATH}'" >&2
    exit 1
fi

# shellcheck source=/dev/null
. "${SHUNIT2_PATH}"
