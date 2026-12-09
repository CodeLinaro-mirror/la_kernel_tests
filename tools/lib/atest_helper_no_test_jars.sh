#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0

#
# Keeps host test jars off TradeFed's classpath when atest starts TradeFed.
#
# Our own scripts neither run nor source this file. run_test_only.sh hands it
# to atest through ATEST_HELPER, and atest's launcher, atest_tradefed.sh, then
# sources it in place of its own helper:
#
#   if [[ -z "${ATEST_HELPER}" ]]; then
#       ATEST_HELPER="$(dirname $0)/atest_script_help.sh"
#   fi
#   source $ATEST_HELPER
#
# atest's helper puts every jar under $ANDROID_HOST_OUT_TESTCASES/*/ on the
# classpath when that variable is set, and 'envsetup.sh' sets it. Some of those
# jars carry android.app.Application. gRPC then takes the workstation for an
# Android device, finds no server, and TradeFed ends at start-up with
# "No functional server found".
#
# So this file hides the variable, lets atest's helper do everything it always
# does, and puts the variable back, because TradeFed itself needs it to find
# test files.
#
# Rules this file has to keep. tests/atest_helper_test.sh checks each of them.
#
#   * It exits for one reason only: atest's helper is not there. The launcher
#     does not look at the result of 'source', so after a 'return' it would
#     carry on and start Java without a classpath. And because it does not
#     look, nothing else may end it here: it carries on today when atest's
#     helper ends with a status other than 0, and it must with this file too.
#   * 'export' when the variable is put back. After 'unset', a plain
#     assignment would not reach TradeFed.
#   * atest's helper is sourced at the top level, as the launcher sources it,
#     and not inside a function. In a function, what it sets with 'declare'
#     would be gone again before the launcher needs it. That is why the names
#     below carry a prefix where a function would have used 'local'.
#   * No change to "$@": those are TradeFed's arguments. Nothing of this
#     file's own is left behind, neither a variable nor a function.
#
# More in mixed_build_test_runner/docs/troubleshooting.md, section 10.
#

# Puts the variable back, forgets everything this file defined, this function
# included, and ends with the status it is given.
function _ah_finish() {
    if [[ -n "${_ah_testcases}" ]]; then
        export ANDROID_HOST_OUT_TESTCASES="${_ah_testcases}"
    fi
    unset -v _ah_atest_helper _ah_testcases
    unset -f _ah_finish
    return "$1"
}

# "$0" is atest's launcher, because the launcher sources this file. atest's
# own helper is the file next to it.
_ah_atest_helper="$(dirname "$0")/atest_script_help.sh"
if [[ ! -r "${_ah_atest_helper}" ]]; then
    echo "atest_helper_no_test_jars.sh: cannot read atest's own helper, ${_ah_atest_helper}." >&2
    echo "kernel/tests/tools/run_test_only.sh gave this file to atest through ATEST_HELPER." >&2
    echo "See kernel/tests/tools/mixed_build_test_runner/docs/troubleshooting.md, section 10." >&2
    exit 1
fi

# Only a variable that has a value adds jars. An empty one is left exactly as
# it is, like one that is not set.
_ah_testcases="${ANDROID_HOST_OUT_TESTCASES:-}"
if [[ -n "${_ah_testcases}" ]]; then
    unset -v ANDROID_HOST_OUT_TESTCASES
fi

# shellcheck source=/dev/null
source "${_ah_atest_helper}"
_ah_finish "$?"
