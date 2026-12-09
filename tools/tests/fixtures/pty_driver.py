#!/usr/bin/env python3
"""Plays keystrokes against an interactive shell on a real pseudo-terminal.

Shell tests use this to press Ctrl+C, Ctrl+Z and Ctrl+\\ the way a person at a
terminal does. Sending the signal with 'kill' is not the same thing: a terminal
delivers it to every process in the foreground process group at once, and job
control ("Stopped", 'fg', 'kill %%') only exists on a terminal.

usage: pty_driver.py [options] STEP...

The shell is 'bash --norc --noprofile --noediting -i', started with every
signal at its default and the prompt set to 'PROMPT> '. Terminal echo is off,
so the transcript holds what the commands print and not what was typed. TERM
is 'dumb', so that no program writes colour codes into the transcript; pass
'--env TERM=...' to change that.

Steps, played in order:
  line:TEXT             type TEXT and press Enter
  key:NAME              press ctrl-c, ctrl-z or ctrl-backslash
  expect:REGEX          wait until REGEX shows up in output not matched so far
  expect@SEC:REGEX      the same, waiting at most SEC seconds
  absent@SEC:REGEX      fail if REGEX shows up within SEC seconds
  sleep:SEC             let SEC seconds pass (output is still collected)
  file@SEC:PATH         wait until PATH exists and is not empty
  signal:NAME:PIDFILE   send signal NAME to the PID stored in PIDFILE, and to
                        nothing else
  hangup                close the terminal, as closing its window would

Exit status: 0 when every step succeeded, 1 when one failed, 2 for a mistake in
the arguments. On failure the step and the end of the transcript go to stderr.

When the last step has been played, whatever is still running in the shell's
session is killed. With --left-running FILE those processes are first given a
moment to end by themselves, and the ones that did not are listed in FILE. A
test that checks afterwards whether a process is gone needs this: without it
the answer would be yes even if the command under test had left it running.
"""

import argparse
import fcntl
import os
import pty
import re
import select
import signal
import struct
import subprocess
import sys
import termios
import time

KEYS = {"ctrl-c": b"\x03", "ctrl-z": b"\x1a", "ctrl-backslash": b"\x1c"}
PROMPT = "PROMPT> "
# What a login session starts a program with. The process that runs the tests
# may itself have been started with some of these ignored.
DEFAULTED = (signal.SIGINT, signal.SIGQUIT, signal.SIGTERM, signal.SIGHUP,
             signal.SIGTSTP, signal.SIGTTIN, signal.SIGTTOU, signal.SIGPIPE)


class Terminal:
    """An interactive bash on a pseudo-terminal."""

    def __init__(self, env, cwd, log=None):
        self.log = log
        self.master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 50, 300, 0, 0))
        attrs = termios.tcgetattr(slave)
        attrs[3] &= ~termios.ECHO
        termios.tcsetattr(slave, termios.TCSANOW, attrs)

        def become_session_leader():
            for signum in DEFAULTED:
                signal.signal(signum, signal.SIG_DFL)
            os.setsid()
            fcntl.ioctl(slave, termios.TIOCSCTTY, 0)

        self.shell = subprocess.Popen(
            ["bash", "--norc", "--noprofile", "--noediting", "-i"],
            stdin=slave, stdout=slave, stderr=slave, env=env, cwd=cwd,
            preexec_fn=become_session_leader)
        os.close(slave)
        self.text = ""
        self.mark = 0
        self.open = True

    def pump(self, seconds):
        """Collects output for the given time."""
        end = time.monotonic() + seconds
        while True:
            left = end - time.monotonic()
            if left <= 0:
                return
            if not self.open:
                time.sleep(min(left, 0.05))
                continue
            ready, _, _ = select.select([self.master], [], [], min(left, 0.05))
            if not ready:
                continue
            try:
                data = os.read(self.master, 65536)
            except OSError:
                data = b""
            if not data:
                # The shell and everything else that held the terminal is gone.
                time.sleep(min(left, 0.05))
                continue
            text = data.decode("utf-8", "replace").replace("\r", "")
            self.text += text
            if self.log:
                # As it arrives, so that a run that hangs can be looked at.
                self.log.write(text)
                self.log.flush()

    def expect(self, pattern, timeout):
        end = time.monotonic() + timeout
        while True:
            match = re.search(pattern, self.text[self.mark:], re.MULTILINE)
            if match:
                self.mark += match.end()
                return True
            if time.monotonic() >= end:
                return False
            self.pump(0.03)

    def absent(self, pattern, seconds):
        self.pump(seconds)
        return re.search(pattern, self.text[self.mark:], re.MULTILINE) is None

    def send(self, data):
        os.write(self.master, data)

    def hangup(self):
        if self.open:
            os.close(self.master)
            self.open = False

    def members(self):
        """The processes in the shell's session: not the shell, and no zombies."""
        found = []
        for name in os.listdir("/proc"):
            if not name.isdigit() or int(name) == self.shell.pid:
                continue
            try:
                with open(f"/proc/{name}/stat") as handle:
                    # "pid (name) state ppid pgrp session ..."; the name may
                    # contain anything, so cut at the last ") ".
                    fields = handle.read().rpartition(") ")[2].split()
                with open(f"/proc/{name}/cmdline", "rb") as handle:
                    command = handle.read().replace(b"\0", b" ").decode("utf-8", "replace")
            except OSError:
                continue
            if len(fields) > 3 and fields[3] == str(self.shell.pid) and fields[0] != "Z":
                found.append((int(name), command.strip() or "?"))
        return found

    def close(self, settle=0.0):
        """Kills whatever is left in the shell's session, and returns what it was.

        Processes that are about to end get up to 'settle' seconds to do so.
        """
        end = time.monotonic() + settle
        left = self.members()
        while left and time.monotonic() < end:
            self.pump(0.05)
            left = self.members()
        for pid, _ in left:
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass
        self.hangup()
        self.shell.kill()
        self.shell.wait()
        return left


def split_step(step):
    """'expect@5:abc' -> ('expect', 5.0, 'abc')."""
    head, sep, rest = step.partition(":")
    name, _, seconds = head.partition("@")
    if name not in ("hangup",) and not sep:
        raise ValueError(f"step '{step}' needs a ':'")
    return name, (float(seconds) if seconds else None), rest


def play(terminal, step, default_timeout):
    """Plays one step. Returns an error text, or None when it succeeded."""
    name, seconds, rest = split_step(step)
    timeout = default_timeout if seconds is None else seconds
    if name == "line":
        terminal.send(rest.encode() + b"\n")
    elif name == "key":
        if rest not in KEYS:
            raise ValueError(f"unknown key '{rest}'")
        terminal.send(KEYS[rest])
    elif name == "expect":
        if not terminal.expect(rest, timeout):
            return f"did not see /{rest}/ within {timeout:g}s"
    elif name == "absent":
        if not terminal.absent(rest, timeout):
            return f"saw /{rest}/, which must not appear"
    elif name == "sleep":
        terminal.pump(float(rest))
    elif name == "file":
        end = time.monotonic() + timeout
        while not (os.path.exists(rest) and os.path.getsize(rest) > 0):
            if time.monotonic() >= end:
                return f"{rest} did not appear within {timeout:g}s"
            terminal.pump(0.05)
    elif name == "signal":
        signal_name, _, pid_file = rest.partition(":")
        try:
            with open(pid_file) as handle:
                pid = int(handle.read().strip())
            os.kill(pid, getattr(signal, "SIG" + signal_name))
        except (OSError, ValueError, AttributeError) as error:
            return f"could not send SIG{signal_name}: {error}"
    elif name == "hangup":
        terminal.hangup()
    else:
        raise ValueError(f"unknown step '{step}'")
    return None


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--env", action="append", default=[], metavar="KEY=VALUE",
                        help="set a variable in the shell's environment")
    parser.add_argument("--cwd", help="directory the shell starts in")
    parser.add_argument("--transcript", metavar="FILE",
                        help="write everything the terminal shows to FILE, as it arrives")
    parser.add_argument("--timeout", type=float, default=15.0, metavar="SEC",
                        help="how long 'expect' and 'file' wait by default")
    parser.add_argument("--left-running", metavar="FILE",
                        help="write to FILE which processes were still running in the "
                             "shell's session after the last step, one 'PID COMMAND' "
                             "per line; they are killed all the same")
    parser.add_argument("--settle", type=float, default=1.0, metavar="SEC",
                        help="with --left-running: how long such processes get to end "
                             "by themselves before they are listed")
    parser.add_argument("steps", nargs="+", metavar="STEP")
    args = parser.parse_args()

    env = dict(os.environ, PS1=PROMPT, TERM="dumb")
    for item in args.env:
        key, sep, value = item.partition("=")
        if not sep:
            parser.error(f"--env needs KEY=VALUE, got '{item}'")
        env[key] = value
    try:
        for step in args.steps:
            split_step(step)
    except ValueError as error:
        parser.error(str(error))

    log = open(args.transcript, "w") if args.transcript else None
    terminal = Terminal(env, args.cwd, log)
    failure = None
    left = []
    try:
        if not terminal.expect(re.escape(PROMPT), 10):
            failure = "the shell never printed its first prompt"
        for step in args.steps:
            if failure:
                break
            try:
                problem = play(terminal, step, args.timeout)
            except ValueError as error:
                parser.error(str(error))
            if problem:
                failure = f"step '{step}': {problem}"
        terminal.pump(0.2)
    finally:
        left = terminal.close(args.settle if args.left_running else 0.0)
        if log:
            log.close()
    if args.left_running:
        with open(args.left_running, "w") as handle:
            for pid, command in left:
                handle.write(f"{pid} {command}\n")

    if failure:
        print(f"pty_driver: {failure}", file=sys.stderr)
        print("--- end of the transcript ---", file=sys.stderr)
        for line in terminal.text.splitlines()[-40:]:
            print("| " + line, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
