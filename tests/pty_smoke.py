#!/usr/bin/env python3
"""Interactive startup smoke test for flesh.

The glibc terminal bug (libc's tcgetattr writing a larger `struct termios`
than Zig's kernel-layout `posix.termios`) only showed up when the line
editor put the terminal in raw mode. Unit and differential tests run
non-interactively, so they never reached it. This test drives the real
interactive path under a PTY and fails if the shell dies or misbehaves.

Usage: tests/pty_smoke.py [path/to/flesh]
"""

import fcntl
import os
import pty
import select
import signal
import struct
import sys
import termios
import time

MARKER = b"__FLESH_SMOKE_OK__"
TIMEOUT = 10.0


def main() -> int:
    binary = sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/flesh"
    if not os.path.exists(binary):
        print(f"pty_smoke: {binary}: not found", file=sys.stderr)
        return 2

    pid, fd = pty.fork()
    if pid == 0:  # child
        os.environ.setdefault("TERM", "xterm-256color")
        try:
            os.execv(binary, [binary, "-i"])
        except OSError as e:
            print(f"pty_smoke: exec {binary}: {e}", file=sys.stderr)
            os._exit(127)

    # Give the child a sane window size; a 0x0 PTY is not a realistic terminal.
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))

    out = b""
    sent = False
    deadline = time.time() + TIMEOUT
    while time.time() < deadline:
        r, _, _ = select.select([fd], [], [], 0.2)
        if r:
            try:
                chunk = os.read(fd, 8192)
            except OSError:
                break
            if not chunk:
                break
            out += chunk
        if not sent and (out or time.time() > deadline - TIMEOUT + 1.0):
            # Wait for the first prompt (or a moment) so we type at a real prompt.
            try:
                os.write(fd, b"echo " + MARKER + b"; exit 0\n")
            except OSError:
                pass
            sent = True
        if MARKER in out:
            break

    if not sent:
        try:
            os.write(fd, b"echo " + MARKER + b"; exit 0\n")
        except OSError:
            pass

    # Reap the child, waiting briefly if it is still alive.
    status = None
    for _ in range(50):
        wpid, st = os.waitpid(pid, os.WNOHANG)
        if wpid == pid:
            status = st
            break
        time.sleep(0.1)
    if status is None:
        os.kill(pid, signal.SIGKILL)
        _, status = os.waitpid(pid, 0)

    try:
        os.close(fd)
    except OSError:
        pass

    if os.WIFSIGNALED(status):
        sig = os.WTERMSIG(status)
        print(f"pty_smoke: FAIL: killed by signal {sig} ({signal.Signals(sig).name})",
              file=sys.stderr)
        sys.stderr.buffer.write(out)
        return 1
    if MARKER not in out:
        print("pty_smoke: FAIL: marker not seen (shell did not run the command)",
              file=sys.stderr)
        sys.stderr.buffer.write(out)
        return 1
    code = os.WEXITSTATUS(status)
    if code != 0:
        print(f"pty_smoke: FAIL: shell exited {code}", file=sys.stderr)
        return 1

    print("pty_smoke: ok")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
