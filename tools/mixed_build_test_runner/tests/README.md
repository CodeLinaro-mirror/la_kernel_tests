# Shell tests for `mixed_build_test_runner.sh`

These drive the runner end to end inside a sandbox where `launch_cvd.sh`,
`flash_device.sh`, `run_test_only.sh`, `adb`, `acloud` and `pontis` are all
stubs. Nothing reaches a real device, a real build or the cloud.

Tests for the scripts the runner calls live in
[`../../tests/`](../../tests/); the shared harness and the sandbox builder come
from there too.

## Running them

```bash
cd kernel/tests/tools/mixed_build_test_runner

make test          # shell suites + the Python reporter tests
make test-sh       # shell suites only (no venv needed)
make test-fast     # skip the cases that wait for real timeouts
make test-one T=cleanup
```

Or directly:

```bash
tests/run_all.sh
bash tests/device_cleanup_test.sh
```

## Suites

| File | What it protects |
| :--- | :--- |
| `launch_timeout_test.sh` | launch and flash deadlines fire, and a killed launch takes its whole process group with it |
| `atest_log_parse_test.sh` | a missing "Test logs:" line degrades the job instead of aborting the run and leaking a device, and the results are still found when a coding agent starts atest and that line is never printed |
| `device_cleanup_test.sh` | only instances this run created are deleted, and `acloud delete --all` is never issued |
| `config_template_test.sh` (shunit2) | the tracked templates carry no serial, pinned build id or real internal branch name (the repo is mirrored to AOSP), and `--generate-config` prints exactly those templates |
| `signal_handling_test.sh` (shunit2) | Ctrl+C, Ctrl+\\, Ctrl+Z, SIGTERM, a closed terminal and output piped into `tee`: the running step stops with everything it started, the device of the interrupted job is deleted and no other, every key is answered with a message, and no job gets a result it did not earn or loses one it did |

`device_cleanup_test.sh` is the one to keep green. The scenarios in it come
from a real incident where somebody else's Cuttlefish instance was deleted.

## Note on `signal_handling_test.sh`

It presses the keys on a real pseudo-terminal, through
[`../../tests/fixtures/pty_driver.py`](../../tests/fixtures/pty_driver.py);
[`../../tests/README.md`](../../tests/README.md) says why and how. Each case
waits for the runner's own output before it presses a key, and where a moment
is too short to hit, a stub holds it open (`install_pausing_sed` in the sandbox
builder). The messages the suite looks for are the ones a user reads, so a
reworded message means updating the suite, and the README table it summarises.

## Note on `atest_log_parse_test.sh`

Its last two sections patch the *sandbox copy* of the runner back to the
pre-fix code, to prove the old behaviour really did abort, and really did lose
the results of an agent run. If either line is ever reworded, the patch stops
applying and the section skips with a message rather than reporting a phantom
failure. Update the snippet in the test when that happens.
