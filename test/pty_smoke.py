#!/usr/bin/env python3
"""Interactive PTY end-to-end tests for bin/alchemsh."""

import fcntl
import json
import os
import pty
import select
import shutil
import struct
import subprocess
import sys
import tempfile
import termios
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.path.join(ROOT, "bin", "alchemsh")

# Record history into a throwaway file instead of the user's real
# ~/.alchemsh_history.jsonl (HOME stays untouched so tool shims keep working).
HISTFILE_DIR = tempfile.mkdtemp(prefix="alchemsh-pty-hist-")
HISTFILE = os.path.join(HISTFILE_DIR, "history.jsonl")


def set_winsize(fd, rows, cols):
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))


def wait_exit(proc, master, timeout=5.0):
    """Wait for exit while draining the PTY master.

    macOS PTY buffers are small; if nobody reads the master, the shell can
    block writing its final output and never exit.
    """
    end = time.time() + timeout
    while time.time() < end:
        rc = proc.poll()
        if rc is not None:
            return rc
        r, _, _ = select.select([master], [], [], 0.05)
        if r:
            try:
                os.read(master, 4096)
            except OSError:
                pass
    raise subprocess.TimeoutExpired(proc.args, timeout)


def main():
    master, slave = pty.openpty()
    set_winsize(master, 24, 80)

    env = dict(os.environ, ALCHEMSH_STARSHIP="0", ALCHEMSH_HISTFILE=HISTFILE)
    proc = subprocess.Popen(
        [BIN, "--no-rc"],
        stdin=slave,
        stdout=slave,
        stderr=slave,
        env=env,
        close_fds=True,
        start_new_session=True,
    )
    os.close(slave)

    def read_until(needle, timeout=6.0):
        buf = b""
        end = time.time() + timeout
        while time.time() < end:
            r, _, _ = select.select([master], [], [], 0.05)
            if r:
                try:
                    chunk = os.read(master, 4096)
                except OSError:
                    break
                if not chunk:
                    break
                buf += chunk
                if needle in buf:
                    return buf
        raise AssertionError(
            f"Timed out waiting for {needle!r}; got:\n{buf.decode('utf-8', 'replace')}"
        )

    def send(data):
        os.write(master, data)

    try:
        read_until(b"> ", timeout=8.0)
        print("[OK] prompt started")

        # 1. Bind a variable to verify context survives Ctrl-C later
        send(b"saved_val = 77\r")
        read_until(b"=> 77", timeout=5.0)
        read_until(b"> ", timeout=5.0)
        print("[OK] elixir binding")

        # 2. Bracketed paste of a multi-line Elixir expression (should not submit mid-paste)
        send(b"\x1b[200~fn ->\n  100 + 23\nend.()\x1b[201~\r")
        read_until(b"=> 123", timeout=5.0)
        read_until(b"> ", timeout=5.0)
        print("[OK] bracketed multiline paste")

        # 3. Live SIGWINCH resize while typing
        send(b"echo resize")
        time.sleep(0.1)
        set_winsize(master, 30, 100)
        time.sleep(0.1)
        send(b"_ok\r")
        read_until(b"resize_ok", timeout=5.0)
        read_until(b"> ", timeout=5.0)
        print("[OK] live SIGWINCH resize")

        # 4. Ctrl-C interrupts an infinite Elixir loop and preserves prior context
        send(b"Stream.cycle([1]) |> Enum.count()\r")
        time.sleep(0.25)
        send(b"\x03")
        read_until(b"> ", timeout=5.0)
        send(b"saved_val\r")
        read_until(b"=> 77", timeout=5.0)
        read_until(b"> ", timeout=5.0)
        print("[OK] Ctrl-C interrupted infinite Elixir loop and preserved binding")

        # 5. Focus event escape sequence + quoted keyword + splice
        send(b"\x1b[Iecho \"at the end\" #{40 + 2}\r")
        read_until(b"at the end 42", timeout=5.0)
        read_until(b"> ", timeout=5.0)
        print("[OK] focus escape + quoted keyword + splice")

        # 6. Inline abbreviation expansion + lazy streaming pipe
        send(b"abbr eh echo hello\r")
        read_until(b"> ", timeout=5.0)
        send(b"eh world\r")
        read_until(b"hello world", timeout=5.0)
        read_until(b"> ", timeout=5.0)
        print("[OK] inline abbreviation expansion")

        send(b"yes y | stream |> Enum.take(3)\r")
        read_until(b'["y", "y", "y"]', timeout=5.0)
        read_until(b"> ", timeout=5.0)
        print("[OK] lazy streaming pipe in PTY")

        # 7. Control keys (Ctrl-L clear, Ctrl-A/Ctrl-K/Ctrl-W, CSI-u Ctrl-L)
        send(b"hello world")
        time.sleep(0.1)
        send(b"\x0c")  # Ctrl-L
        read_until(b"\x1b[2J\x1b[H", timeout=5.0)
        send(b"\x01\x0b")  # Ctrl-A then Ctrl-K (clears line)
        send(b"\x1b[108;5u")  # CSI-u Ctrl-L
        read_until(b"\x1b[2J\x1b[H", timeout=5.0)
        print("[OK] Ctrl-L, Ctrl-A/K, and CSI-u control keys")

        # 8. Native multi-stage C pipeline + heredoc in PTY
        send(b"echo alpha beta gamma | tr a-z A-Z | wc -w\r")
        read_until(b"3", timeout=5.0)
        read_until(b"> ", timeout=5.0)
        print("[OK] native multi-stage C pipeline")

        send(b"cat <<EOF\r")
        read_until(b"... ", timeout=5.0)
        send(b"hello heredoc\r")
        read_until(b"... ", timeout=5.0)
        send(b"EOF\r")
        read_until(b"hello heredoc", timeout=5.0)
        read_until(b"> ", timeout=5.0)
        print("[OK] interactive multi-line heredoc")

        # 8. Job control: sleep 30 -> Ctrl-Z -> jobs -> fg -> Ctrl-C
        send(b"sleep 30\r")
        time.sleep(0.25)
        send(b"\x1a")
        read_until(b"stopped", timeout=5.0)
        read_until(b"> ", timeout=5.0)

        send(b"jobs\r")
        read_until(b"sleep 30", timeout=5.0)
        read_until(b"> ", timeout=5.0)

        send(b"fg\r")
        time.sleep(0.2)
        send(b"\x03")
        read_until(b"> ", timeout=5.0)
        print("[OK] job control (Ctrl-Z / jobs / fg / Ctrl-C)")

        # 9. Ctrl-C interrupts a long-running function alias; the session survives.
        # Sync on output-only markers: OSC 133;B ends each rendered prompt, and
        # read_until discards what it reads past the needle.
        prompt_end = b"\x1b]133;B"
        send(b'Alchemsh.alias("spin", fn _ -> Process.sleep(:infinity) end)\r')
        read_until(b"=> {:fun", timeout=5.0)
        read_until(prompt_end, timeout=5.0)
        send(b"spin\r")
        time.sleep(0.4)
        send(b"\x03")
        read_until(b"[130]", timeout=5.0)
        read_until(prompt_end, timeout=5.0)
        send(b'IO.puts("after_" <> "spin")\r')
        read_until(b"after_spin", timeout=5.0)
        read_until(prompt_end, timeout=5.0)
        print("[OK] Ctrl-C interrupts a function alias")

        # 10. Ctrl-X followed by a plain letter is a bindable chord
        send(b'Alchemsh.bind("ctrl-x g", "echo chord_" <> "ok")\r')
        read_until(b"=> :ok", timeout=5.0)
        read_until(prompt_end, timeout=5.0)
        send(b"\x18g")
        read_until(b"chord_ok", timeout=5.0)
        read_until(prompt_end, timeout=5.0)
        print("[OK] Ctrl-X <letter> chord binding")

        # 7. Clean exit
        send(b"exit 0\r")
        rc = wait_exit(proc, master, timeout=5.0)
        assert rc == 0, f"expected exit 0, got {rc}"
        print("[OK] clean exit 0")
    finally:
        os.close(master)
        if proc.poll() is None:
            proc.kill()

    test_starship()


def test_starship():
    import shutil

    if not shutil.which("starship"):
        print("[SKIP] starship not installed")
        return

    master, slave = pty.openpty()
    set_winsize(master, 24, 100)
    env = dict(os.environ, TERM="xterm-256color", ALCHEMSH_HISTFILE=HISTFILE)
    env.pop("ALCHEMSH_STARSHIP", None)

    proc = subprocess.Popen(
        [BIN, "--no-rc"],
        stdin=slave,
        stdout=slave,
        stderr=slave,
        cwd=ROOT,
        env=env,
        close_fds=True,
        start_new_session=True,
    )
    os.close(slave)

    def read_until(needle, timeout=6.0):
        buf = b""
        end = time.time() + timeout
        while time.time() < end:
            r, _, _ = select.select([master], [], [], 0.05)
            if r:
                try:
                    chunk = os.read(master, 4096)
                except OSError:
                    break
                if not chunk:
                    break
                buf += chunk
                if needle in buf:
                    return buf
        raise AssertionError(
            f"Starship test timed out waiting for {needle!r}; got:\n{buf.decode('utf-8', 'replace')}"
        )

    try:
        boot = read_until(b"alchemsh", timeout=8.0)
        assert b"\\[" not in boot, f"raw bash escape wrappers leaked: {boot!r}"
        os.write(master, b"echo starship_ok\r")
        read_until(b"starship_ok", timeout=5.0)
        os.write(master, b"\x0c")
        read_until(b"\x1b[2J\x1b[H", timeout=5.0)
        os.write(master, b"exit 0\r")
        rc = wait_exit(proc, master, timeout=5.0)
        assert rc == 0, f"expected exit 0, got {rc}"
        print("[OK] starship prompt + Ctrl-L in PTY")
    finally:
        os.close(master)
        if proc.poll() is None:
            proc.kill()


def history_commands(path, since=0):
    try:
        with open(path) as f:
            entries = [json.loads(line) for line in f if line.strip()]
    except FileNotFoundError:
        return []
    return [e.get("cmd") for e in entries if e.get("ts", 0) >= since]


def check_history_isolated(started):
    markers = {"saved_val = 77", "echo starship_ok"}
    recorded = set(history_commands(HISTFILE))
    missing = markers - recorded
    assert not missing, f"test commands missing from ALCHEMSH_HISTFILE: {missing}"
    real = os.path.join(os.path.expanduser("~"), ".alchemsh_history.jsonl")
    leaked = markers & set(history_commands(real, since=started))
    assert not leaked, f"test commands leaked into {real}: {leaked}"
    print("[OK] history isolated in ALCHEMSH_HISTFILE (real history untouched)")


if __name__ == "__main__":
    started = int(time.time())
    try:
        main()
        check_history_isolated(started)
    finally:
        shutil.rmtree(HISTFILE_DIR, ignore_errors=True)
