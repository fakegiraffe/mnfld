#!/usr/bin/env python3
"""Exercise the actual client/daemon/PTY lifecycle on Linux or macOS."""

import argparse
import errno
import fcntl
import os
from pathlib import Path
import pty
import re
import select
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import termios
import time


class Client:
    def __init__(self, binary, config, env, *arguments):
        master, slave = pty.openpty()
        self.original = termios.tcgetattr(slave)
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 800, 384))
        pid = os.fork()
        if pid == 0:
            os.close(master)
            os.setsid()
            fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
            for fd in (0, 1, 2):
                os.dup2(slave, fd)
            if slave > 2:
                os.close(slave)
            os.execve(binary, [binary, "-c", str(config), *arguments], env)
        os.close(slave)
        self.pid, self.fd = pid, master
        self.output = bytearray()

    def send(self, data):
        os.write(self.fd, data)

    def until(self, token, timeout=10):
        data = bytearray()
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if not select.select([self.fd], [], [], 0.05)[0]:
                continue
            try:
                chunk = os.read(self.fd, 65536)
            except OSError as error:
                if error.errno == errno.EIO:
                    break
                raise
            if not chunk:
                break
            data.extend(chunk)
            self.output.extend(chunk)
            if token in data:
                return bytes(data)
        raise AssertionError(f"missing {token!r}; output tail: {bytes(data[-1500:])!r}")

    def finish(self, expected=0):
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            pid, status = os.waitpid(self.pid, os.WNOHANG)
            if pid:
                self.pid = None
                actual = os.waitstatus_to_exitcode(status)
                assert actual == expected, f"client exit: expected {expected}, got {actual}"
                assert termios.tcgetattr(self.fd) == self.original, "outer terminal attributes not restored"
                os.close(self.fd)
                self.fd = None
                return
            if select.select([self.fd], [], [], 0.05)[0]:
                try:
                    self.output.extend(os.read(self.fd, 65536))
                except OSError as error:
                    if error.errno != errno.EIO:
                        raise
        raise AssertionError("client did not exit")

    def close(self):
        if self.pid is not None:
            try:
                os.kill(self.pid, signal.SIGTERM)
                os.waitpid(self.pid, 0)
            except ProcessLookupError:
                pass
            self.pid = None
        if self.fd is not None:
            os.close(self.fd)
            self.fd = None


def exercise(binary, root):
    config = root / "config"
    config.write_text("")
    shell = root / "shell"
    shell.write_text("""#!/bin/sh
stty -echo
printf '%s\n' "$$" >> "$MNFLD_SMOKE_PIDFILE"
counter=0
printf 'SMOKE_READY'
while IFS= read -r command; do
    case "$command" in
        state) counter=$((counter + 1)); printf 'STATE:%s:END' "$counter" ;;
        size) printf 'SIZE:'; stty size; printf 'SIZE_END' ;;
        emit) printf '\\033]9;SMOKE '; sleep 0.02; printf 'alert ✓\\007\\007ALERT_END' ;;
        background) (sleep 0.5; printf '\\033]9;SMOKE background\\007') & printf 'BACKGROUND_ARMED' ;;
        quit) exit 0 ;;
    esac
done
""")
    shell.chmod(0o700)
    runtime = root / "runtime"
    runtime.mkdir(mode=0o700)
    pidfile = root / "shell-pids"
    env = dict(os.environ, XDG_RUNTIME_DIR=str(runtime), XDG_CONFIG_HOME=str(root), SHELL=str(shell), TERM="xterm-kitty", MNFLD_SMOKE_PIDFILE=str(pidfile))
    session = "smoke"
    clients = []
    session_socket = runtime / "mnfld" / f"{session}.sock"

    def start(*arguments):
        client = Client(binary, config, env, *arguments)
        clients.append(client)
        client.until(b"SMOKE_READY")
        return client

    def state(client, expected):
        client.send(b"state\n")
        client.until(f"STATE:{expected}:END".encode())

    try:
        client = start("new", session)
        state(client, 1)
        client.send(b"emit\n")
        output = client.until(b"ALERT_END")
        expected = "\x1b]9;SMOKE alert ✓\x1b\\\x07".encode()
        assert output.count(expected) == 1, f"OSC 9/BEL forwarding: {output!r}"

        fcntl.ioctl(client.fd, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 1200, 640))
        os.kill(client.pid, signal.SIGWINCH)
        for _ in range(5):
            client.send(b"size\n")
            output = client.until(b"SIZE_END")
            if re.search(rb"SIZE:37\s+118", output):
                break
            time.sleep(0.05)
        else:
            raise AssertionError(f"pane resize did not reach the PTY: {output!r}")

        client.send(b"\x02%")
        client.until(b"SMOKE_READY")
        state(client, 1)
        client.send(b"\x02x")
        state(client, 2)
        client.send(b"background\n")
        client.until(b"BACKGROUND_ARMED")
        client.send(b"\x02c")
        client.until(b"\x1b]9;SMOKE background\x1b\\")
        state(client, 1)
        client.send(b"\x02w")
        state(client, 3)

        client.send(b"\x02d")
        client.finish()
        listed = subprocess.check_output([binary, "-c", str(config), "list"], env=env)
        assert session.encode() in listed, "detached session missing from list"
        client = start("attach", session)
        state(client, 4)

        displaced = client
        client = start("attach", "--force", session)
        displaced.finish(expected=1)
        state(client, 5)
        client.send(b"quit\n")
        client.finish()
        deadline = time.monotonic() + 3
        while session_socket.exists() and time.monotonic() < deadline:
            time.sleep(0.01)
        assert not session_socket.exists(), "daemon socket remains after shell exit"
        print("PASS: startup, terminal restore, alerts, resize, split/close, background tab, detach/reattach, force attach, exit", flush=True)
    finally:
        for client in clients:
            client.close()
        # This socket belongs only to this temporary test session.
        if session_socket.exists():
            kind = socket.SOCK_STREAM if sys.platform == "darwin" else socket.SOCK_SEQPACKET
            try:
                with socket.socket(socket.AF_UNIX, kind) as connection:
                    connection.settimeout(1)
                    connection.connect(str(session_socket))
                    connection.sendall(struct.pack("<IHBBI", 0x44464E4D, 1, 5, 0, 0))
            except OSError:
                pass
        # If a failure interrupted the protocol, end only the test shells.
        if pidfile.exists():
            for line in pidfile.read_text().splitlines():
                try:
                    os.killpg(int(line), signal.SIGTERM)
                except ProcessLookupError:
                    pass


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    arguments = parser.parse_args()
    binary = str(arguments.binary.resolve(strict=True))
    # macOS's default temporary directory can exceed sockaddr_un's path limit.
    with tempfile.TemporaryDirectory(prefix="mnfld-smoke-", dir="/tmp") as directory:
        exercise(binary, Path(directory))


if __name__ == "__main__":
    main()
