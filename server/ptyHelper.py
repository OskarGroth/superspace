#!/usr/bin/env python3
"""Minimal POSIX PTY bridge for Superspace interactive terminals.

Uses Python 3 stdlib exclusively (zero C++ native addons). Allocates a real PTY
in a new session with a controlling terminal so job control, Ctrl+C, resizing
(TIOCSWINSZ + SIGWINCH), and isatty(0) work natively.

Framing protocol (newline-delimited JSON over stdio):
  stdin  (Node -> Python):
    {"op": "input",  "data": "<base64>"}
    {"op": "resize", "cols": <int>, "rows": <int>}
    {"op": "signal", "sig": "SIGINT"|"SIGTERM"|"SIGHUP"}
  stdout (Python -> Node):
    {"op": "output", "data": "<base64>"}
    {"op": "exit",   "code": <int|null>, "signal": <str|null>}
"""

import argparse
import base64
import errno
import fcntl
import json
import os
import pty
import select
import signal
import struct
import sys
import termios
import time

MIN_COLS = 20
MAX_COLS = 400
MIN_ROWS = 5
MAX_ROWS = 200
READ_CHUNK_BYTES = 16384

ALLOWED_SIGNALS = {
    "SIGINT": signal.SIGINT,
    "SIGTERM": signal.SIGTERM,
    "SIGHUP": signal.SIGHUP,
}


def clamp(val, lo, hi, fallback):
    try:
        n = int(val)
    except (TypeError, ValueError):
        return fallback
    if n < lo:
        return lo
    if n > hi:
        return hi
    return n


def set_winsize(fd, rows, cols):
    winsize = struct.pack("HHHH", rows, cols, 0, 0)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, winsize)


def emit(obj):
    line = (json.dumps(obj, separators=(",", ":")) + "\n").encode("utf-8")
    try:
        sys.stdout.buffer.write(line)
        sys.stdout.buffer.flush()
        return True
    except (BrokenPipeError, OSError):
        return False


def kill_pgrp_safe(pgid, sig):
    try:
        os.killpg(pgid, sig)
    except (ProcessLookupError, PermissionError, OSError):
        pass


def decode_wait_status(status):
    if os.WIFEXITED(status):
        return os.WEXITSTATUS(status), None
    if os.WIFSIGNALED(status):
        sig_num = os.WTERMSIG(status)
        try:
            sig_name = signal.Signals(sig_num).name
        except ValueError:
            sig_name = "SIG{}".format(sig_num)
        return None, sig_name
    return None, None


def try_reap(pid):
    try:
        waited_pid, status = os.waitpid(pid, os.WNOHANG)
        if waited_pid == pid:
            return decode_wait_status(status)
    except ChildProcessError:
        return None, None
    return None


def drain_master(master_fd, max_rounds=16):
    for _ in range(max_rounds):
        try:
            rlist, _, _ = select.select([master_fd], [], [], 0.025)
        except (OSError, ValueError):
            break
        if not rlist:
            break
        try:
            data = os.read(master_fd, READ_CHUNK_BYTES)
        except BlockingIOError:
            break
        except OSError as exc:
            if exc.errno in (errno.EIO, errno.EBADF):
                break
            break
        if not data:
            break
        if not emit({"op": "output", "data": base64.b64encode(data).decode("ascii")}):
            break


def terminate_child_pgrp(pid, extra_pgrp=None):
    """Send SIGHUP then SIGTERM (and SIGKILL fallback) to shell + foreground pgrps so zero orphans survive."""
    pgrps = [pid]
    if extra_pgrp and extra_pgrp > 0 and extra_pgrp != pid and extra_pgrp != os.getpgrp():
        pgrps.append(extra_pgrp)

    def signal_all(sig):
        for pg in pgrps:
            kill_pgrp_safe(pg, sig)

    res = try_reap(pid)

    # 1. SIGHUP (standard terminal hangup)
    signal_all(signal.SIGHUP)
    deadline = time.monotonic() + 0.20
    while res is None and time.monotonic() < deadline:
        res = try_reap(pid)
        if res is not None:
            break
        time.sleep(0.02)

    # 2. SIGTERM (still signal extra job-control pgrps even if shell already exited)
    signal_all(signal.SIGTERM)
    deadline = time.monotonic() + 0.35
    while res is None and time.monotonic() < deadline:
        res = try_reap(pid)
        if res is not None:
            break
        time.sleep(0.02)

    # 3. SIGKILL fallback so neither shell nor foreground job-control pgrp can linger
    signal_all(signal.SIGKILL)
    if res is not None:
        return res
    try:
        _, status = os.waitpid(pid, 0)
        return decode_wait_status(status)
    except ChildProcessError:
        return None, "SIGKILL"


def main():
    parser = argparse.ArgumentParser(description="Superspace POSIX PTY bridge")
    parser.add_argument("--cwd", required=True, help="Initial working directory")
    parser.add_argument("--shell", required=True, help="Path to shell executable")
    parser.add_argument("--cols", type=int, default=100, help="Initial terminal columns")
    parser.add_argument("--rows", type=int, default=28, help="Initial terminal rows")
    parser.add_argument("--no-login", action="store_true", help="Do not pass -l to shell")
    args = parser.parse_args()

    cols = clamp(args.cols, MIN_COLS, MAX_COLS, 100)
    rows = clamp(args.rows, MIN_ROWS, MAX_ROWS, 28)
    cwd = args.cwd
    shell = args.shell
    no_login = bool(args.no_login)

    if not os.path.isdir(cwd):
        sys.stderr.write("ptyHelper: invalid cwd: {}\n".format(cwd))
        sys.exit(2)

    initial_ppid = os.getppid()
    shutdown_requested = False

    def handle_shutdown_signal(_signum, _frame):
        nonlocal shutdown_requested
        shutdown_requested = True

    signal.signal(signal.SIGTERM, handle_shutdown_signal)
    signal.signal(signal.SIGHUP, handle_shutdown_signal)
    signal.signal(signal.SIGINT, handle_shutdown_signal)

    master_fd, slave_fd = pty.openpty()
    try:
        set_winsize(slave_fd, rows, cols)
    except OSError:
        pass

    pid = os.fork()
    if pid == 0:
        # Child process: detach into new session & claim controlling TTY.
        try:
            os.close(master_fd)
            for sig_reset in (
                signal.SIGPIPE,
                signal.SIGINT,
                signal.SIGTERM,
                signal.SIGHUP,
                signal.SIGTSTP,
                signal.SIGTTIN,
                signal.SIGTTOU,
            ):
                try:
                    signal.signal(sig_reset, signal.SIG_DFL)
                except (OSError, ValueError):
                    pass

            os.setsid()
            try:
                fcntl.ioctl(slave_fd, termios.TIOCSCTTY, 0)
            except OSError:
                pass

            os.dup2(slave_fd, 0)
            os.dup2(slave_fd, 1)
            os.dup2(slave_fd, 2)
            if slave_fd > 2:
                os.close(slave_fd)

            os.chdir(cwd)
            argv = [shell] if no_login else [shell, "-l"]
            os.execv(shell, argv)
        except Exception as exc:
            try:
                os.write(2, "ptyHelper: exec failed: {}\n".format(exc).encode("utf-8", "replace"))
            except OSError:
                pass
            os._exit(127)

    # Parent process: close slave fd immediately so master receives EOF/EIO on child exit.
    os.close(slave_fd)

    stdin_fd = sys.stdin.fileno()
    try:
        os.set_blocking(master_fd, False)
    except OSError:
        pass
    try:
        os.set_blocking(stdin_fd, False)
    except OSError:
        pass

    stdin_buf = bytearray()
    master_out_buf = bytearray()
    stdin_open = True
    master_eof = False
    stdout_broken = False
    exit_result = None

    def process_command(raw_line):
        nonlocal cols, rows
        if not raw_line:
            return
        try:
            msg = json.loads(raw_line.decode("utf-8", "replace"))
        except ValueError:
            return
        if not isinstance(msg, dict):
            return
        op = msg.get("op")
        if op == "input":
            b64 = msg.get("data")
            if isinstance(b64, str) and b64:
                try:
                    decoded = base64.b64decode(b64)
                    if decoded:
                        master_out_buf.extend(decoded)
                except ValueError:
                    pass
        elif op == "resize":
            new_cols = clamp(msg.get("cols"), MIN_COLS, MAX_COLS, cols)
            new_rows = clamp(msg.get("rows"), MIN_ROWS, MAX_ROWS, rows)
            cols, rows = new_cols, new_rows
            try:
                set_winsize(master_fd, rows, cols)
            except OSError:
                pass
            kill_pgrp_safe(pid, signal.SIGWINCH)
        elif op == "signal":
            sig_name = msg.get("sig")
            sig_obj = ALLOWED_SIGNALS.get(sig_name)
            if sig_obj is not None:
                kill_pgrp_safe(pid, sig_obj)

    try:
        while True:
            # Check parent death or explicit helper shutdown.
            if shutdown_requested or stdout_broken or not stdin_open or os.getppid() != initial_ppid:
                exit_result = terminate_child_pgrp(pid)
                if not stdout_broken:
                    drain_master(master_fd, max_rounds=4)
                break

            # Check whether child has already exited.
            reaped = try_reap(pid)
            if reaped is not None:
                exit_result = reaped
                drain_master(master_fd)
                break

            if master_eof:
                # Master closed before waitpid caught child exit; wait briefly for real status.
                deadline = time.monotonic() + 0.5
                while time.monotonic() < deadline:
                    reaped = try_reap(pid)
                    if reaped is not None:
                        exit_result = reaped
                        break
                    time.sleep(0.01)
                if exit_result is None:
                    exit_result = terminate_child_pgrp(pid)
                break

            rlist = [master_fd]
            if stdin_open:
                rlist.append(stdin_fd)
            wlist = [master_fd] if master_out_buf else []

            try:
                readable, writable, _ = select.select(rlist, wlist, [], 0.05)
            except InterruptedError:
                continue
            except (OSError, ValueError):
                break

            if master_fd in readable:
                try:
                    chunk = os.read(master_fd, READ_CHUNK_BYTES)
                    if not chunk:
                        master_eof = True
                    else:
                        if not emit({"op": "output", "data": base64.b64encode(chunk).decode("ascii")}):
                            stdout_broken = True
                            continue
                except BlockingIOError:
                    pass
                except OSError as exc:
                    if exc.errno in (errno.EIO, errno.EBADF):
                        master_eof = True
                    elif exc.errno not in (errno.EAGAIN, errno.EINTR):
                        master_eof = True

            if stdin_fd in readable:
                try:
                    data = os.read(stdin_fd, 65536)
                    if not data:
                        stdin_open = False
                    else:
                        stdin_buf.extend(data)
                        while True:
                            nl = stdin_buf.find(b"\n")
                            if nl == -1:
                                break
                            line = bytes(stdin_buf[:nl]).strip()
                            del stdin_buf[: nl + 1]
                            process_command(line)
                except BlockingIOError:
                    pass
                except OSError as exc:
                    if exc.errno not in (errno.EAGAIN, errno.EINTR):
                        stdin_open = False

            if master_fd in writable and master_out_buf:
                try:
                    written = os.write(master_fd, bytes(master_out_buf))
                    if written > 0:
                        del master_out_buf[:written]
                except BlockingIOError:
                    pass
                except OSError as exc:
                    if exc.errno in (errno.EIO, errno.EBADF, errno.EPIPE):
                        master_out_buf.clear()
                        master_eof = True
                    elif exc.errno not in (errno.EAGAIN, errno.EINTR):
                        master_out_buf.clear()
    finally:
        fg_pgrp = None
        try:
            fg_pgrp = os.tcgetpgrp(master_fd)
        except OSError:
            pass
        if exit_result is None or (fg_pgrp and fg_pgrp != pid):
            term_res = terminate_child_pgrp(pid, fg_pgrp)
            if exit_result is None:
                exit_result = term_res
        try:
            os.close(master_fd)
        except OSError:
            pass

    if not stdout_broken:
        code, sig = exit_result if exit_result is not None else (None, None)
        emit({"op": "exit", "code": code, "signal": sig})


if __name__ == "__main__":
    main()
