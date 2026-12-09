# Mixed Build Test Runner

`mixed_build_test_runner` is an automated orchestration tool designed to run ATest test suites (such as VTS LTP) across a matrix of different Android builds. It supports both **Cuttlefish (Virtual Devices)** and **Physical Devices**, manages device provisioning/teardown automatically, features a robust auto-resume system, and generates beautiful HTML and CSV test reports.

---

## Quick Start

1. **Initialize Android Environment**:
   Before running the script, make sure you have initialized your Android build environment:
   ```bash
   source build/envsetup.sh
   lunch aosp_cf_x86_64_only_phone-trunk_staging-userdebug
   ```

2. **Setup Python Reporter Environment (One-time setup)**:
   The tool uses a Python module to generate beautiful HTML and CSV reports. You must install its dependencies first:
   ```bash
   make setup
   ```

3. **Create your own matrix from a template**:
   Only the templates are tracked by git. Copy one to `configs/local_<name>.json`
   (gitignored) and fill it in; see [Configuration File](#configuration-file-json).
   ```bash
   cp configs/ltp_virtual.template.json configs/local_ltp.json
   ```

4. **Run a basic matrix test**:
   Pass your matrix configuration JSON file using the `-c` flag.
   ```bash
   ./mixed_build_test_runner.sh -c configs/local_ltp.json
   ```

5. **Run and reuse the same virtual device**:
   If you are testing locally and want to save time launching and deleting Cuttlefish, you can tell the script to reuse the device across jobs.
   ```bash
   ./mixed_build_test_runner.sh -c configs/local_ltp.json --reuse-device
   ```

---

## Configuration File (JSON)

The tool relies on a JSON configuration file to define the execution matrix.
Start from one of the two templates in `configs/`:

| Template | Use it for |
| :--- | :--- |
| [`ltp_virtual.template.json`](configs/ltp_virtual.template.json) | Cuttlefish across the GKI branches. Runs as-is. |
| [`ltp_physical.template.json`](configs/ltp_physical.template.json) | A physical device. Replace every `<PLACEHOLDER>` and set `serial_port` (or pass `-s`). |

Copy a template to `configs/local_<name>.json` before editing, or print it with
`--generate-config`:
```bash
./mixed_build_test_runner.sh --generate-config physical > configs/local_phys.json
```

> [!IMPORTANT]
> Only `configs/*.template.json` is tracked; every other file in `configs/` is
> gitignored. This repository is mirrored to AOSP, so keep device serials,
> pinned build ids and internal branch or device names in your local copy,
> never in a template.

* **`build_id`**: `"latest"` or a numeric id. Templates always use `"latest"`;
  pin ids in your local copy when you need a reproducible run.
* **`serial_port`** *(physical only)*: required unless passed via `-s`. Empty in
  the template on purpose, so an unfilled copy fails instead of flashing the
  wrong device.
* **`device_type`**: Must be `"virtual"` (Cuttlefish) or `"physical"`.
* **`builds`**: Defines the artifacts to fetch (`pb`: Platform Build, `kb`: Kernel Build, `vkb`: Vendor Kernel Build, `sb`: System Build).
* **`flash_timeout`** *(optional, default `30m`)*: Upper bound on a single
  physical job's provisioning step.
* **`launch_timeout`** *(optional, default `30m`)*: Upper bound on a single
  virtual job's `launch_cvd.sh` run.
* **`test_timeout`** *(optional, default `3h`)*: Upper bound on a single job's
  ATest run.
* **`device_wait_timeout`** *(optional, default `3m`)*: How long to keep looking
  for the device after it has been flashed and rebooted, before giving up on the
  job.

All four accept GNU `timeout` duration strings (`90s`, `45m`, `2h`) and can also
be overridden per-invocation via the `DEFAULT_FLASH_TIMEOUT`,
`DEFAULT_LAUNCH_TIMEOUT`, `DEFAULT_TEST_TIMEOUT` and
`DEFAULT_DEVICE_WAIT_TIMEOUT` environment variables. The polling interval used
while waiting comes from `DEFAULT_DEVICE_POLL_INTERVAL` (default `5s`).

> `flash_timeout`, `launch_timeout` and `test_timeout` are **safety nets**, not
> normal-path budgets. Their job is to stop one wedged device from consuming an
> entire overnight matrix run — which matters a lot when every job in the matrix
> shares the same physical device. Don't tune them down aggressively: a healthy
> cold-cache flash can legitimately take tens of minutes because of the artifact
> download. Genuine hangs are caught in seconds by the per-command timeouts
> inside `flash_device.sh`.

> `launch_timeout` is the only protection the Cuttlefish path has. acloud
> applies its own boot budget, but that budget covers just one of the SSH calls
> it makes while bringing a device up; the others have no timeout and no
> keepalive, so a half dead connection can hold a job forever. A healthy launch
> takes 5 to 6 minutes, but the timings are erratic — waiting for the SSH server
> alone ranged from 27 to 200 seconds across three measured runs — so leave
> plenty of headroom.

> `device_wait_timeout` is different: it is a **tolerance window**, not a kill
> switch. A device bridged over the network (Pontis) routinely disappears for
> tens of seconds after a reboot while the bridge reconnects. Without this
> window the job fails instantly even though the device is about to come back.
> Raise it if your bridge is slow; lowering it below roughly a minute mostly
> just makes the runner fragile.

---

## Smart State Management (3-State Model)

The script tracks the outcome of every job and categorizes them into three distinct states:
1. **`SUCCESS`**: The device launched, tests ran, and **0** test cases failed.
2. **`COMPLETED_WITH_FAILURES`**: The device launched and tests ran successfully, but **some test cases failed**. *(Note: This is a normal outcome indicating a regression was caught, not a script crash).*
3. **`ERROR`**: The infrastructure crashed (e.g., Cuttlefish failed to boot, ADB disconnected, ATest crashed).

---

## Command-Line Options

### General Execution
| Flag | Description |
| :--- | :--- |
| `-c, --config <file>` | **[Required]** Path to your JSON matrix configuration file. |
| `--generate-config [virtual\|physical]` | Print the matching template from `configs/` to stdout and exit. (Default: `virtual`) |
| `-od, --output-dir <dir>` | Directory to save logs and reports. (Default: `reports/`) |
| `-j, --job-id <id>` | Run **only** the specific job matching this ID from the JSON. |
| `-t, --test <suite>` | Override the test suite specified in the JSON config. |
| `-s, --serial-number <sn>` | Override the serial number (ADB port) for physical devices. |
| `--dry-run` | Print the jobs that would be executed without actually launching devices or running tests. |
| `--fail-fast` | Immediately abort the matrix run if any job encounters an **`ERROR`** (crashes). Jobs with `COMPLETED_WITH_FAILURES` will **not** trigger the abort. |

### Device Management
| Flag | Description |
| :--- | :--- |
| `--keep-device`<br>`--no-teardown` | Do not delete the virtual device after the job finishes. Useful for manual debugging after a run. |
| `--reuse-device` | Look for an existing, running virtual device from a previous job and reuse it instead of launching a new one. **Implies `--keep-device`**. This massively speeds up testing on the same machine. |
| `--skip-initial-flash` | Skip the physical device flashing step (`flash_device.sh`) **only** for the first physical job in the queue. Extremely useful when resuming a matrix on a device that is already flashed. |

### Environment variables
| Variable | Effect |
| :--- | :--- |
| `ATEST_HELPER` | Leave it unset. The tests then run with the jars of unrelated host tests kept off TradeFed's classpath, and each job's log says so. Start the run with `ATEST_HELPER=` (the empty value) to get atest's own classpath back. See [troubleshooting, section 10](docs/troubleshooting.md#10-tradefed-ends-at-start-up-with-no-functional-server-found). |

### How virtual devices are cleaned up

The runner never issues `acloud delete --all`. That would remove every
Cuttlefish device you own, including ones you started by hand in another
terminal. Instead it works out which instance belongs to the job, trying three
things in order:

1. **The adb port**, when the launch succeeded and returned a serial. This is
   exact.
2. **The acloud report file**, when acloud stopped on its own — for example
   because it hit its own boot timeout. The report names the instance.
3. **The one instance that appeared during the launch and carries this job's
   build id.** This is the only evidence left when the launch had to be killed,
   because acloud writes its report after `create` returns and never gets that
   far. A launch creates exactly one instance, so if several matching devices
   appeared at once — which happens when you start a device with the same build
   id in another terminal — the runner cannot tell them apart and **leaves all
   of them alone**.

If none of these identifies an instance, **nothing is deleted** and the run
prints the `acloud delete --instance-names` command to finish the job by hand.
The same applies with `--keep-device`: the summary at the end names the
instances that were left running.

> A launch that is killed by `launch_timeout` leaves the remote instance behind
> for a moment. Killing the process cannot reach into the cloud, which is why
> step 3 above exists. Stopping the runner with Ctrl+C goes through the same
> teardown; see [Stopping or pausing a run](#stopping-or-pausing-a-run).

---

## Stopping or pausing a run

A run can be stopped or paused from the keyboard at any time. Whatever you
press, the runner prints what the key did and what you can do next, so the
table is a summary and not something to remember.

| Key | What happens |
| :--- | :--- |
| `Ctrl+C` | The step that is running (launching, flashing, testing) is stopped, together with everything it started. Whatever is still running 10 seconds later is killed; a second `Ctrl+C` kills it at once. Then the virtual device of the interrupted job is deleted, a summary is printed and the runner exits with status 130. |
| `Ctrl+C` while that device is being deleted | Ignored for the first 2 seconds, so that an impatient second key press does not leave a cloud instance running. After that it skips the deletion: the runner prints how to find and delete the device by hand, and exits. |
| `Ctrl+\` | Quits at once. Everything the run started on this machine is killed, nothing is cleaned up, and the exit status is 131. The runner still prints how to find a device it left behind. |
| `Ctrl+Z` | Pauses. Everything the current step started on this machine is frozen, and `fg` continues it. Tests that are already running on the device are not paused, and the test time limit keeps counting. `kill %%` on the paused run works like `Ctrl+C`. |

`kill <pid>` (SIGTERM) and closing the terminal (SIGHUP) are treated like
`Ctrl+C`, with exit status 143 and 129. A closed terminal never skips the
device deletion.

What else to expect:

* **The interrupted job gets no result.** It is not recorded as passed, failed
  or aborted, and `--resume` runs it again. Jobs that finished before keep
  their results. The summary prints the exact `--resume` command line.
* **A job that had finished its tests keeps its result.** If the key arrives
  while such a job is deleting its device or having its result written down,
  that is left to finish first, and the run stops before the next job.
* **The matrix report is not generated** for a run that was stopped. The
  summary prints the command that generates it for the jobs that did finish.
* **The upload atest does for the interrupted job is not finished.** atest
  leaves a helper running that uploads results and logs after atest itself has
  exited. That helper is stopped together with everything else the test step
  started, so the page atest printed for that job (`Test Result uploaded to
  ...`) only has what was uploaded up to then.
* **`--keep-device` is honoured.** The device is left running and the summary
  names it.
* **A physical device that was being flashed may be left half flashed.** The
  summary says so.
* **Everything is also written to `<output-dir>/<RUN_ID>/interrupt.log`:** the
  messages printed from the key press on, and what the device deletion that
  followed printed. That is where to look when the terminal was closed, or
  when the output was piped into a program such as `tee`, which dies of the
  same `Ctrl+C`. In that case the messages go to the terminal directly as well.

Limits worth knowing:

* A signal sent to the runner's process alone (`kill <pid>`), unlike a key, is
  acted on at once while a device is launched, flashed, tested or deleted. In
  the short stretches between those steps it is acted on when the helper that
  is running has ended; for `acloud list` that can take up to a minute.
* `Ctrl+Z` between two steps stops the runner the way it stops any program,
  without a message of its own. `fg` continues it.
* `Ctrl+\` cannot keep the small helper programs that happen to be in the
  foreground (`jq`, `sed`, `cp`) from dumping core. The steps themselves are
  killed and do not.
* A test stage that ends at its own time limit (`test_timeout`), as opposed to
  by a key, can still leave TradeFed running. See
  [docs/troubleshooting.md](docs/troubleshooting.md).
* If the terminal is closed while a job that finished its tests is already
  deleting its device, that deletion is left running, but `acloud` is then
  printing to a terminal that is gone. Whether it still completes has not been
  tested, so check `acloud list` when you are back. A deletion that starts
  after the terminal was closed does not depend on the terminal.

---

## Resuming Interrupted Runs

If your machine restarts, a job crashes midway (e.g., Cuttlefish fails to boot) or you stopped the run with `Ctrl+C`, you do not need to start over! The runner uses a `.run_state_<config>` file in the `out/` directory to track progress.

> **IMPORTANT**: `--resume` and `--resume-from` are **mutually exclusive**. Do not use them together.

### 1. The Auto-Resume (`--resume`)
The smartest and most common way to recover.
```bash
./mixed_build_test_runner.sh -c configs/local_ltp.json --resume
```
* **What it does**: It reads the state file and groups logs under the original `RUN_ID`.
* **Skipping logic**: It will **skip** any job marked as `SUCCESS` or `COMPLETED_WITH_FAILURES` (since we already have their reports). It will automatically retry jobs marked as `ERROR` and continue to the unexecuted jobs.

### 2. Manual Resume (`--resume-from <job_id>`)
Use this when you want to forcefully dictate where to restart.
```bash
./mixed_build_test_runner.sh -c configs/local_ltp.json --resume-from cf_14_6_1
```
* **What it does**: It skips all jobs preceding the specified `job_id` and begins execution exactly at that job.
* **Pre-flight Safety**: To prevent generating incomplete "ghost" reports, the script will strictly verify that all jobs preceding your target were completed (either `SUCCESS` or `COMPLETED_WITH_FAILURES`). If an earlier job was skipped or had an `ERROR`, the script will abort and warn you.

### How to reset a run?
If you want to start completely fresh and wipe the old state, simply run the script **without** `--resume` or `--resume-from`. The tool will safely truncate the previous state file and start a brand new run.

---

## Reports

When the matrix finishes, the python-based `matrix-reporter` generates the results inside `reports/<RUN_ID>/`:
1. **`matrix_report.html`**: A highly visual, interactive HTML dashboard comparing test results side-by-side across all builds.
2. **`matrix_report.csv`**: A spreadsheet-friendly CSV containing the Detailed Test Matrix, perfect for importing into Excel or Google Spreadsheets for filtering and pivot tables.
3. **`matrix_report.md`**: A GitHub-flavored Markdown table containing the Detailed Test Matrix, ideal for sharing in bug reports, documents, and code reviews.
4. **Raw Logs**: Individual ATest logs for each job are stored in their respective subdirectories.

*(If the reporter fails to run, ensure you have set up the Python virtual environment by running `make setup` in the root directory).*
