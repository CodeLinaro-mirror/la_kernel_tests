#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0
#
# Regression tests for run_test_only.sh TradeFed command construction.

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

suite() {
    :
}

if [[ ! -f "${SHUNIT2_PATH}" ]]; then
    echo "FATAL ERROR: Cannot find required library '${SHUNIT2_PATH}'" >&2
    exit 1
fi

# shellcheck source=/dev/null
. "${SHUNIT2_PATH}"
