#!/usr/bin/env python3
"""Detach a child process and record its native PID.

Used by scripts/test-e2e.sh: the shell's $! names the subshell that
forks the helper, not the process that ends up running, so a PID
recorded from $! (or from a setsid wrapper) is dead by the time the
caller reads it. This helper creates a new session with os.setsid
(no external setsid binary, so macOS works too), records os.getpid()
-- the PID the exec'd process keeps -- to the pidfile, then execs the
command. The caller polls for the pidfile instead of trusting $!.
"""

import os
import sys


def main() -> int:
    if len(sys.argv) < 3:
        print(
            "usage: launch_detached.py <pidfile> <command> [args...]",
            file=sys.stderr,
        )
        return 2
    pidfile, argv = sys.argv[1], sys.argv[2:]
    try:
        os.setsid()
    except OSError:
        # Already a process-group leader: the PID recorded below is
        # still the native PID of the exec'd process.
        pass
    try:
        with open(pidfile, "w", encoding="ascii") as fh:
            fh.write(f"{os.getpid()}\n")
            fh.flush()
    except OSError as exc:
        print(f"launch_detached: cannot write pidfile {pidfile}: {exc}", file=sys.stderr)
        return 1
    try:
        os.execvp(argv[0], argv)
    except OSError as exc:
        print(f"launch_detached: cannot exec {argv[0]}: {exc}", file=sys.stderr)
        return 127
    return 1  # unreachable: execvp replaces this process


if __name__ == "__main__":
    sys.exit(main())
