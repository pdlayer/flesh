#!/usr/bin/env python3
"""Case-insensitive completion smoke test for flesh.

Types a lower-case prefix for an upper-case file name and an upper-case
prefix for a lower-case file name, completes with Tab in both cases,
runs the completed command with Enter, and checks the file contents
actually printed.

Usage: tests/pty_complete.py [path/to/flesh]
"""

import fcntl
import os
import pty
import re
import select
import signal
import struct
import sys
import tempfile
import termios
import time

TIMEOUT = 25.0


def drain(fd, out, seconds):
    deadline = time.time() + seconds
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
    return out


def main() -> int:
    binary = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/flesh")
    if not os.path.exists(binary):
        print(f"pty_complete: {binary}: not found", file=sys.stderr)
        return 2

    home = tempfile.mkdtemp(prefix="flesh-pty-complete-")
    with open(os.path.join(home, "README.md"), "w") as f:
        f.write("README_MARKER_CONTENT\n")
    with open(os.path.join(home, ".fleshrc"), "w") as f:
        f.write("# FLESHRC_MARKER_CONTENT\n")

    pid, fd = pty.fork()
    if pid == 0:
        os.environ["TERM"] = "xterm-256color"
        os.environ["HOME"] = home
        os.chdir(home)
        try:
            os.execv(binary, [binary, "-i"])
        except OSError as e:
            print(f"pty_complete: exec {binary}: {e}", file=sys.stderr)
            os._exit(127)

    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))

    out = b""
    out = drain(fd, out, 2.0)
    os.write(fd, b"cat rea\t")
    out = drain(fd, out, 1.0)
    os.write(fd, b"\n")
    out = drain(fd, out, 1.5)
    os.write(fd, b"cat ~/.FLES\t")
    out = drain(fd, out, 1.0)
    os.write(fd, b"\n")
    out = drain(fd, out, 1.5)

    try:
        os.close(fd)
    except OSError:
        pass
    try:
        os.kill(pid, signal.SIGKILL)
    except OSError:
        pass
    try:
        os.waitpid(pid, 0)
    except ChildProcessError:
        pass

    text = out.decode("utf-8", "replace")
    plain = re.sub(
        r"\x1b\[[0-9;?]*[A-Za-z@~]|\x1b\][^\x07]*\x07|\x1b[()][0-9A-B]|\x1b.",
        "",
        text,
    )
    checks = [
        ("lowercase prefix completes README", "README_MARKER_CONTENT" in plain),
        ("uppercase prefix completes .fleshrc", "FLESHRC_MARKER_CONTENT" in plain),
    ]
    failed = [name for name, ok in checks if not ok]
    if failed:
        print(f"pty_complete: FAIL: {', '.join(failed)}", file=sys.stderr)
        sys.stderr.buffer.write(out)
        return 1

    print("pty_complete: ok")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
