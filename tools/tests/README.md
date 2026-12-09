# Shell tests for `kernel/tests/tools`

Tests for the scripts that live one directory up: `common_lib.sh`,
`lib/device_util.sh`, `lib/atest_helper_no_test_jars.sh`, `launch_cvd.sh`,
`run_test_only.sh` and the device-detection helpers in `flash_device.sh`.

Tests for `mixed_build_test_runner.sh` itself live in
[`../mixed_build_test_runner/tests/`](../mixed_build_test_runner/tests/).

## Running them

```bash
cd kernel/tests/tools

make test                  # everything
make test-fast             # skip the cases that wait for real timeouts
make test-one T=device_util   # only suites matching 'device_util'
make test-all              # also runs the mixed_build_test_runner suites
```

Or directly:

```bash
tests/run_all.sh
SKIP_SLOW=1 tests/run_all.sh
bash tests/device_util_test.sh
```

Nothing here touches a real device, a real build or the cloud. Every external
binary (`adb`, `fastboot`, `pontis`, `acloud`, `repo`, `atest`) is replaced by
a stub.

## Layout

| Path | Contents |
| :--- | :--- |
| `common_lib_test.sh` | shunit2 suite for `common_lib.sh` |
| `atest_helper_test.sh` | shunit2 suite for `lib/atest_helper_no_test_jars.sh`, sourced the way atest sources it: by a stand-in for atest's TradeFed launcher |
| `device_util_test.sh` | Pontis resolution, transport probing, `device_util::init` |
| `launch_cvd_test.sh` | `ACLOUD_BOOT_TIMEOUT_SECS`, `--report-file` |
| `run_test_only_test.sh` | TradeFed invocation and environment variable placement; what is handed to atest (`ATEST_HELPER`) |
| `run_with_timeout_test.sh` | exit codes, process-group kill, terminal job control |
| `run_with_timeout_signals_test.sh` | shunit2 suite: Ctrl+C, Ctrl+\\, Ctrl+Z, SIGTERM and a closed terminal while a command runs under `run_with_timeout` |
| `wait_for_condition_test.sh` | `duration_to_seconds`, `wait_for_condition`, init wait budget |
| `lib/test_common.sh` | shared `check` / `check_range` / skip helpers |
| `fixtures/` | stub binaries and the sandbox builder |
| `fixtures/pty_driver.py` | presses keys on a real pseudo-terminal; see below |
| `fixtures/pty_helpers.sh` | process checks for the suites that press keys |

## Two frameworks, on purpose (for now)

`common_lib_test.sh`, `run_test_only_test.sh`, `atest_helper_test.sh` and
`run_with_timeout_signals_test.sh` use **shunit2**
(`external/shflags/lib/shunit2`), which is the framework this repository
already had. The last one is the shunit2 half of the `run_with_timeout` tests;
`run_with_timeout_test.sh` holds the older half.

Everything else uses the lightweight harness in `lib/test_common.sh`. Those
suites grew out of debugging sessions and were adopted as regression tests
as-is; porting them to shunit2 is tracked as follow-up work in
[`../mixed_build_test_runner/HANDOFF.md`](../mixed_build_test_runner/HANDOFF.md).

**New tests should prefer shunit2.**

## Conventions

* One suite per unit under test, named `<unit>_test.sh`.
* No absolute paths. Resolve everything from `${BASH_SOURCE[0]}`.
* No writes inside the source tree: use `mktemp -d` and clean up with `trap`.
* A test that needs an unavailable tool calls `require_cmd` and skips, rather
  than failing.
* A case that spends more than a couple of seconds waiting for a real timeout
  goes behind `slow_enabled`, so `SKIP_SLOW=1` stays useful.
* Fixtures use obviously fake identifiers (serials, hostnames, ports). Never
  paste a real device serial into a test, even though nothing talks to it.

## Tests that stand in for atest

`atest_helper_test.sh` and the atest cases of `run_test_only_test.sh` never
start atest. One has a stand-in for atest's TradeFed launcher, the other a
stand-in `atest` that records what it was given.

Two things keep them honest:

* The stand-in launcher begins with the very lines of `atest_tradefed.sh` that
  load the helper. In a platform checkout one case compares them with the real
  file under `tools/asuite/`, so a change in atest shows up here. Elsewhere
  that case is skipped.
* The atest cases of `run_test_only_test.sh` clear the variables of a build
  environment (`TARGET_PRODUCT`, `ANDROID_HOST_OUT`, ...) and `ATEST_HELPER`
  before they start the script, and the stand-in repository has its own
  `build/envsetup.sh`. Without that the outcome depends on the shell the
  tests were started from.

## Tests that press keys

`run_with_timeout_signals_test.sh`, and `signal_handling_test.sh` among the
runner's tests, press Ctrl+C, Ctrl+Z and Ctrl+\\ through
`fixtures/pty_driver.py`. It runs an interactive bash on a real
pseudo-terminal and plays a list of steps against it:

```bash
python3 tests/fixtures/pty_driver.py --transcript /tmp/seen.txt \
    'line:sleep 100' 'sleep:0.5' 'key:ctrl-c' 'expect:PROMPT> '
```

`--help` lists the steps. Sending the signal with `kill` is not a substitute.
A terminal delivers a key to every process in the foreground at once, and
"Stopped", `fg` and `kill %%` exist on a terminal only.

One case of a shunit2 suite can be run by name. When it fails because the
steps did not play out, the message carries the end of what the terminal
showed:

```bash
bash tests/run_with_timeout_signals_test.sh -- test_second_ctrl_c_kills_at_once
```

Keep timing out of such a test wherever possible. Wait for a line of output or
for a file (`expect:`, `file@`) rather than for a number of seconds, and use
the variables that exist for it (`CLEANUP_GUARD_MS`, `RWT_REPEAT_MS`,
`TIMEOUT_KILL_GRACE`) to make an outcome certain instead of likely.

When its steps are done, the driver kills whatever is still running on its
terminal. A test that asks "did the command leave anything behind?" must
therefore ask the driver, with `--left-running FILE`: a look at the process
afterwards finds it gone whether the command stopped it or not. Both suites do
this for every case, in their `play` and `drive` helpers. Only a process that
moved to a session of its own is out of the driver's reach and can be checked
afterwards.

## Writing a new suite

```bash
#!/usr/bin/env bash
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOOLS_DIR="$(dirname "${TESTS_DIR}")"
source "${TESTS_DIR}/lib/test_common.sh"

section "what is being tested"
check "a description of the property" "expected" "$(thing_under_test)"

finish_tests
```
