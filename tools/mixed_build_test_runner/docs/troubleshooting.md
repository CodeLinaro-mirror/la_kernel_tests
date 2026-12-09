# Troubleshooting

Failures that have actually happened here, what caused them, and which test
now stops them coming back.

If you hit something new, add a row rather than a page. The detailed reasoning
belongs in the test that enforces the fix.

| Symptom | Section |
| :--- | :--- |
| Run freezes at "Launching AVD(s) and waiting for boot up" | [1](#1-a-launch-freezes-and-then-dies-exactly-at-the-timeout) |
| A Pontis device is "not found", or flashing never returns | [2](#2-a-pontis-bridged-device-is-not-found-or-hangs) |
| A job fails even though the device is reachable | [3](#3-a-job-fails-but-the-device-is-reachable) |
| Somebody else's Cuttlefish disappeared | [4](#4-a-device-that-was-not-ours-got-deleted) |
| A cloud instance is still running after the matrix ended | [5](#5-a-cloud-instance-is-left-running) |
| The matrix stops after the first job | [6](#6-the-whole-matrix-stops-after-one-job) |
| Every job is listed as a runner crash although its tests passed | [7](#7-every-job-is-reported-as-a-crash-although-the-tests-passed) |
| Ctrl+C gives the prompt back but the run carries on, or does nothing | [8](#8-ctrlc-gives-the-prompt-back-but-the-run-carries-on) |
| TradeFed is still running after a job's tests timed out | [9](#9-tradefed-keeps-running-after-a-test-timeout) |
| TradeFed ends as soon as it starts, with "No functional server found" | [10](#10-tradefed-ends-at-start-up-with-no-functional-server-found) |

---

## 1. A launch freezes, and then dies exactly at the timeout

**Symptom.** The job sits at "Launching AVD(s) and waiting for boot up" and is
killed after exactly the launch timeout, to the second. Running
'launch_cvd.sh' by hand works every time.

**Cause.** This is terminal job control, not a slow boot. GNU 'timeout' puts
its child in a new process group, which is not the terminal's foreground
group. During boot, and only during boot, acloud uses 'ssh -t'. That calls
tcsetattr() to put the terminal in raw mode, and tcsetattr() from a background
process group always raises SIGTTOU, whatever TOSTOP is set to. The whole
group stops. 'timeout' ignores SIGTTOU, so it stays alive and its clock keeps
running, then kills everything at the deadline.

The job was never waiting for boot. It was stopped from the first second.

**How to confirm.** Look at the process states:

```
ps -o pid,pgid,tpgid,stat,cmd -g <pgid>
```

STAT is "T" (stopped), and PGID differs from TPGID. A foreground run has
PGID equal to TPGID and STAT "S+".

**Fix in the tree.** 'run_with_timeout' redirects stdin from /dev/null. A
single '-t' only enters raw mode when stdin is a tty, so ssh prints
"Pseudo-terminal will not be allocated" and carries on. This also turns a
would-be SIGTTIN into a clean EOF.

> [!WARNING]
> Do not "fix" this with 'timeout --foreground'. It works, but only because it
> stops creating a new process group, which means timeout can no longer kill
> the tree. acloud and ssh become orphans and the GCE instance leaks.

**Guarded by** [tools/tests/run_with_timeout_test.sh](../../tests/run_with_timeout_test.sh),
including a control case proving the harness still reproduces the freeze, and
an assertion that '--foreground' does not appear in the implementation.

---

## 2. A Pontis bridged device is "not found", or hangs

Three separate causes have produced this.

**Column shift.** 'pontis devices' prints a TAB separated table, and TYPE can
contain spaces, for example "ADB with optimizations". Splitting on any
whitespace shifts every later column, so PORT is read as "with". Parse with an
explicit tab separator and match TYPE on its first word.

**Wrong endpoint spelling.** adb only accepts "localhost:PORT" and rejects
"tcp:127.0.0.1:PORT" with "device not found". fastboot needs the "tcp:" form.
'pontis_endpoint_for' returns the right shape for the transport asked for.

**A transport that never answers.** 'fastboot getvar' over a TCP transport can
block forever. Never call it directly; use 'fastboot_getvar', which applies a
deadline.

**Guarded by** [tools/tests/device_util_test.sh](../../tests/device_util_test.sh).

---

## 3. A job fails but the device is reachable

**Cause.** 'device_util::init' used to do its own inline detection with no
fallback, so any problem reading Pontis failed the whole job. It also accepted
devices in "offline" or "unauthorized" state as found, because it matched with
a plain grep over 'adb devices'.

**Now.** init delegates to the two find_*_serial helpers, which fall back to
probing each endpoint directly. A broken or missing pontis binary no longer
matters when the device answers.

**Guarded by** [tools/tests/device_util_test.sh](../../tests/device_util_test.sh),
which includes garbled Pontis output and a deleted pontis binary.

---

## 4. A device that was not ours got deleted

**Cause.** The teardown fallback used "acloud delete --all" whenever SERIAL was
empty, which is exactly what happens when a launch fails. Every Cuttlefish the
user had running went with it.

**Rule now.** Identify the instance, in this order:

1. the adb port, when the launch succeeded
2. the instance name in the acloud report file, when acloud failed cleanly
3. the difference between the instance list before and after, when the launch
   was killed and wrote no report

If none of those gives exactly one answer, **delete nothing** and print what
was found. Two instances appearing at once, because a colleague started one
during our launch, must never be resolved by guessing. "--all" is never
correct.

**Guarded by** [tools/mixed_build_test_runner/tests/device_cleanup_test.sh](../tests/device_cleanup_test.sh).

---

## 5. A cloud instance is left running

**Cause.** Killing the process tree does not reclaim the remote machine. A
killed launch leaves a GCE instance running, and billing, for as long as
nobody notices. One survived two hours this way.

A timeout is necessary but never sufficient. Teardown has to run as well, and
it has to run even when the job failed, which is why a failing step must not
abort the script (see section 6).

**Guarded by** [tools/mixed_build_test_runner/tests/device_cleanup_test.sh](../tests/device_cleanup_test.sh),
which asserts teardown still happens after every failure mode.

---

## 6. The whole matrix stops after one job

**Cause.** An unguarded command in a pipeline. When atest printed no
"Test logs:" line, the grep looking for it failed, and that ended the script.
The remaining jobs never ran, and, worse, teardown was skipped so the cloud
instance leaked.

**Rule.** A job may fail. The run may not. Anything that can legitimately find
nothing needs "|| true" and an explicit check afterwards.

**Guarded by** [tools/mixed_build_test_runner/tests/atest_log_parse_test.sh](../tests/atest_log_parse_test.sh),
which also patches the old line back into a sandbox copy to prove the bug was
real.

---

## 7. Every job is reported as a crash although the tests passed

**Symptom.** A coding agent started the matrix. Every job passes, yet the
runner warns "Could not extract ATest log directory", each job directory holds
nothing but 'runner_stdout.log', and the report lists every job under "Runner
Crashes Detected". The same command typed into a terminal works.

**Cause.** atest changes its output when its environment tells it an agent is
the caller ('is_agentic_invocation' in tools/asuite/atest/atest_utils.py).
Results go to stderr, and stdout is sent to /dev/null once logging is set up.
"Test logs:" is printed after that, so it never appears, and it was the only
line the runner looked for. The results were on disk the whole time, in the
directory atest names before it goes quiet:

```
Atest results and logs directory: /tmp/atest_result_<user>/<run>
```

**How to confirm.** In the job's 'runner_stdout.log' that line is at the very
end instead of where atest starts, and there is no "Test logs:". In the
'atest.log' of the directory it names, the result summary is logged as STDERR
and "Test logs:" as STDOUT.

**Now.** When "Test logs:" does not lead to a directory, the runner takes the
one from that line, but only if the 'test_result' in it has content. The line
is printed before atest does any work, so by itself it also matches an atest
that was killed half way, and copying an empty 'test_result' makes the report
show a JSON error for the job instead of the end of its log.

> [!WARNING]
> Do not unset the variables to get the old output back. The same switch keeps
> atest from opening a browser for OAuth and from asking which test was meant,
> and an agent can answer neither.

A report that was lost this way can be rebuilt while /tmp still holds the
directories: copy each one into its job directory and run 'matrix-reporter'
again.

**Guarded by** [tools/mixed_build_test_runner/tests/atest_log_parse_test.sh](../tests/atest_log_parse_test.sh),
which also takes the second lookup back out of a sandbox copy to prove the
results really were lost.

---

## 8. Ctrl+C gives the prompt back, but the run carries on

**Symptom.** Ctrl+C during a launch or a test stage returns to the shell
prompt, or seems to do nothing, while the output of the run keeps coming. The
virtual device is not deleted. Ctrl+\ and Ctrl+Z have no effect either.

**Cause.** Two things together.

'timeout' puts the command in a process group of its own; section 1 explains
why that has to stay. A terminal sends Ctrl+C, Ctrl+\ and Ctrl+Z to the
foreground process group only, so the command never hears of them.

The runner does receive the signal, but bash runs a trap only when the
command it is waiting for has ended, and that command was deaf to the key.
What did die at once were the helpers in the foreground. During a launch or a
flash there are none, so the runner sat there until the step ended by itself,
up to its full time limit. During the tests there is one, the 'tee' that
copied the output. When it died the runner's trap ran and the runner exited
on the spot, without a teardown, while TradeFed, in a session of its own,
kept running.

**How to confirm.** 'ps -o pid,pgid,tpgid,stat,cmd' on the processes of the
stage shows a PGID that differs from TPGID: they are not in the foreground.

**Now.** 'run_with_timeout' starts the command in the background and waits
for it with 'wait', which a trap does interrupt. Its handlers pass the signal
on to every process group the command started, also to the ones that moved to
a session of their own, as TradeFed does when atest starts it. When the
command has ended they hand the signal back to the caller. The runner's
handler then deletes the device of the interrupted job, prints a summary and
exits. What each key does is in the README, under "Stopping or pausing a
run".

**Guarded by** [tools/tests/run_with_timeout_signals_test.sh](../../tests/run_with_timeout_signals_test.sh)
for the library and [tools/mixed_build_test_runner/tests/signal_handling_test.sh](../tests/signal_handling_test.sh)
for the runner. Both press the keys on a real pseudo-terminal, because a
signal sent with 'kill' reaches one process and a key reaches the whole
foreground.

---

## 9. TradeFed keeps running after a test timeout

**Symptom.** A job ends with "Tests timed out", and afterwards a TradeFed
process from that job is still running on the workstation.

**Cause.** At the deadline 'timeout' signals its own process group. atest
starts TradeFed in a session of its own, which is outside that group, and
passes on SIGINT only. The deadline sends SIGTERM, so atest dies and TradeFed
never hears of it.

**Not fixed yet.** After a signal, 'run_with_timeout' finds and kills such
processes (section 8). After a deadline it does not. What has been dealt with
is the part that used to make it worse: the leftover process keeps the test
stage's output open, and the runner no longer waits for it.

**Until then.** 'pgrep -af tradefed' finds it, and 'kill' ends it.

**Guarded by** [tools/mixed_build_test_runner/tests/signal_handling_test.sh](../tests/signal_handling_test.sh),
for the part that is fixed: the run carries on to the next job.

---

## 10. TradeFed ends at start-up with "No functional server found"

**Symptom.** A job fails within a minute of starting its tests, and no test
runs. atest reports:

```
Error starting feature server: io.grpc.ManagedChannelProvider$ProviderNotFoundException: No functional server found.
TradeFed subprocess exited early with exit code=1(CONFIG_EXCEPTION).
```

The device and the test have nothing to do with it.

**Cause.** The jars TradeFed is started with. For a test that does not support
atest's minimal build, which includes LTP and kselftest, atest's launcher
('atest_tradefed.sh') gets the classpath from its helper
('atest_script_help.sh'). When ANDROID_HOST_OUT_TESTCASES is set, and
'envsetup.sh' sets it, that helper adds every jar under
'out/host/linux-x86/testcases/*/'. Those are the jars of whatever host tests
happen to be built, easily more than a hundred, and a few of them carry the
class android.app.Application. gRPC takes that class as proof that it is
running on an Android device and does not look for the kind of server a
workstation has. TradeFed's feature server cannot start.

To see which jars do it:

```
grep -l android/app/Application.class out/host/linux-x86/testcases/*/*.jar
```

**How to confirm.** The reason is in what TradeFed printed. Where that ends up
depends on who started atest. A person at a terminal sees it under
"Unexpected Issue. Raw Output:". When a coding agent started atest, atest
keeps its own output back (section 7), and the reason is only in 'atest.log':
in the job's report directory, or in the directory atest names in
"Atest results and logs directory:". The line "Using TF_PATH:" in the same
place is the classpath. Entries with '/testcases/' in them are the test jars.

**Now.** 'run_test_only.sh' starts atest with ATEST_HELPER pointing at
'lib/atest_helper_no_test_jars.sh'. atest's launcher sources that file in
place of its own helper. The file hides ANDROID_HOST_OUT_TESTCASES, runs
atest's helper, which then adds no test jar, and puts the variable back,
because TradeFed needs it. Every run says so:

```
Keeping host test jars off TradeFed's classpath: ATEST_HELPER=... To run without this, start the run with 'ATEST_HELPER=' (the empty value).
```

Tests that use atest's minimal build are not affected. There atest gives
TradeFed the classpath itself.

**To switch it off,** start the run with ATEST_HELPER set to the empty value:

```
ATEST_HELPER= ./mixed_build_test_runner.sh -c configs/local_ltp.json
```

'run_test_only.sh' leaves ATEST_HELPER alone whenever the caller has set it,
to the empty value or to a helper of their own, and says that it does. Do this
when a test turns out to need one of the host test jars. That shows as a Java
class that cannot be found.

**An atest without the hook.** Only 'atest_tradefed.sh' reads ATEST_HELPER,
and it is not a documented interface. A launcher that does not read it ignores
the setting, and 'run_test_only.sh' warns about that when the launcher has
already been built. The classpath then has to be given in full:

```
export ATEST_HOST_JARS="$ANDROID_HOST_OUT/tradefed/*:$ANDROID_HOST_OUT/framework/atest-tradefed.jar:..."
```

with those of the jars 'atest_tradefed.sh' lists under "deps" that exist in
'$ANDROID_HOST_OUT/framework/'.

**A checkout the launcher cannot take the file from.** atest's launcher
sources the file without quotes around its name. When the path of the checkout
has a space or one of * ? [ in it, or the file cannot be read,
'run_test_only.sh' says so and starts atest without ATEST_HELPER. The way out
is the same as above: give the classpath in full with ATEST_HOST_JARS.

**Guarded by** [tools/tests/atest_helper_test.sh](../../tests/atest_helper_test.sh)
for the file atest sources, with a case that fails when atest changes how its
launcher loads the helper, and by
[tools/tests/run_test_only_test.sh](../../tests/run_test_only_test.sh) for what
'run_test_only.sh' hands to atest. The real fix belongs in atest (b/594521419).

---

## Things that look like fixes but are not

**Raising acloud's --boot-timeout.** The help text does not mention it, but the
default is 450 seconds, minus the time already spent downloading artifacts.
Passing 1200 does not add protection, it loosens the only protection there is
by about three times. It also does not help: under the "Launching AVD(s)"
progress bar there are four ssh calls, and --boot-timeout covers only one of
them. The other three have no timeout at all, and two of them retry five
times. acloud's ssh command line sets neither ConnectTimeout nor
ServerAliveInterval, so a half-dead TCP connection hangs forever. The outer
'run_with_timeout' is the only thing that recovers from that.

'ACLOUD_BOOT_TIMEOUT_SECS' exists in launch_cvd.sh for cases that genuinely
need it, but it is off by default and the command line is byte for byte
unchanged when it is unset.

**'timeout --foreground'.** See section 1.

**Hiding the agent from atest.** See section 7.

**Deleting the jars that carry android.app.Application.** They come back. For
a test without minimal build, atest rebuilds every host module that has a jar
under 'out/host/linux-x86/framework/', and the tests those jars belong to have
one. See section 10.

**Starting the command with a plain 'timeout ... &'.** Waiting with 'wait' is
what lets a trap run, so this looks like all that is needed. A command started
with '&' from a script has SIGINT and SIGQUIT ignored, and so has everything
it starts. It could then not be stopped by either. 'run_with_timeout' puts
both back to the default before it starts 'timeout'.

**Signalling only timeout's process group.** It reaches everything that
stayed in that group. TradeFed does not stay: atest starts it in a session of
its own. 'run_with_timeout' walks the process tree instead, and remembers
what it saw, because a process whose parent has died can no longer be found
from the top.

**Deleting the device in the foreground after Ctrl+C.** People press Ctrl+C
more than once, and the terminal sends every one of them to all foreground
processes. Ignoring the key in the runner does not help the 'sed', 'jq' and
'acloud' that are working out which device to delete: they die of it. The
deletion therefore runs in a background subshell that ignores the signals,
while the runner waits and decides what a key means.

**Trapping Ctrl+Z in the runner itself.** A foreground child stopped by the
same key keeps the runner waiting for it, so the trap never runs and the
terminal is stuck. The only place that handles Ctrl+Z is 'run_with_timeout',
where the command is in the background.
