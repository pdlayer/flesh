#!/usr/bin/env python3
"""Segment-prompt API smoke test for flesh.

Drives a real interactive session and checks custom prompt segments:
ANSI output passes through, non-zero exit hides the segment, segment
options arrive as key=value arguments (after status=/duration_ms=), and
an --async segment fills in when its result lands.

Usage: tests/pty_prompt.py [path/to/flesh]
"""

import fcntl
import os
import pty
import re
import select
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time

RC = """
set -o bash
seg_ok() { printf '\\033[32mOKMARK\\033[0m'; }
seg_hide() { echo SHOULD_NOT_SHOW; return 1; }
seg_args() { case $1 in status=*) echo "ARGS:$1:$3";; esac; }
seg_slow() { sleep 1; echo SLOWMARK; }
prompt segment ok seg_ok
prompt segment hide seg_hide
prompt segment args seg_args --color cyan
prompt segment slow seg_slow --async
export VIRTUAL_ENV="$HOME/venv"
export PATH="$HOME/bin:$PATH"
cd "$HOME/repo"
prompt left ok hide args:depth=3 slow python node git:status char
"""

TIMEOUT = 25.0


def main() -> int:
    binary = sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/flesh"
    if not os.path.exists(binary):
        print(f"pty_prompt: {binary}: not found", file=sys.stderr)
        return 2

    home = tempfile.mkdtemp(prefix="flesh-pty-prompt-")
    rc_path = os.path.join(home, "rc")
    with open(rc_path, "w") as f:
        f.write(RC)

    venv_dir = os.path.join(home, "venv")
    os.makedirs(venv_dir)
    with open(os.path.join(venv_dir, "pyvenv.cfg"), "w") as f:
        f.write("version_info = 9.9.9\n")

    bin_dir = os.path.join(home, "bin")
    os.makedirs(bin_dir)
    node_path = os.path.join(bin_dir, "node")
    with open(node_path, "w") as f:
        f.write("#!/bin/sh\necho v9.9.8\n")
    os.chmod(node_path, 0o755)
    repo = os.path.join(home, "repo")
    os.makedirs(repo)
    with open(os.path.join(repo, "package.json"), "w") as f:
        f.write("{}\n")

    def git(*args):
        subprocess.run(["git", "-C", repo, *args], check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    git("init", "-q", "-b", "main")
    git("config", "user.email", "t@t.t")
    git("config", "user.name", "t")
    with open(os.path.join(repo, "a.txt"), "w") as f:
        f.write("one\n")
    git("add", ".")
    git("commit", "-qm", "init")
    with open(os.path.join(repo, "a.txt"), "a") as f:
        f.write("mod\n")
    with open(os.path.join(repo, "d.txt"), "w") as f:
        f.write("staged\n")
    git("add", "d.txt")
    with open(os.path.join(repo, "c.txt"), "w") as f:
        f.write("new\n")

    pid, fd = pty.fork()
    if pid == 0:
        os.environ["TERM"] = "xterm-256color"
        os.environ["HOME"] = home
        try:
            os.execv(binary, [binary, "-i", "--rcfile", rc_path])
        except OSError as e:
            print(f"pty_prompt: exec {binary}: {e}", file=sys.stderr)
            os._exit(127)

    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))

    out = b""
    sent = False
    start = time.time()
    deadline = start + TIMEOUT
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
        if not sent and time.time() > start + 3.0:
            try:
                os.write(fd, b"true\n")
            except OSError:
                pass
            sent = True
        if sent and time.time() > start + 10.0:
            break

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
        ("sync ANSI segment", "OKMARK" in plain),
        ("raw colour reaches terminal", "\x1b[32mOKMARK" in text),
        ("non-zero exit hides segment", "SHOULD_NOT_SHOW" not in plain),
        ("context+option args", "ARGS:status=0:depth=3" in plain),
        ("async segment fills in", "SLOWMARK" in plain),
        ("python venv version", "python 9.9.9" in plain),
        ("node version", "node 9.9.8" in plain),
        ("git status counts", "main +1 ~1 ?1" in plain),
    ]
    failed = [name for name, ok in checks if not ok]
    if failed:
        print(f"pty_prompt: FAIL: {', '.join(failed)}", file=sys.stderr)
        sys.stderr.buffer.write(out)
        return 1

    print("pty_prompt: ok")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
