#!/usr/bin/env python3
"""Run App against a controlling terminal that can really hang up."""

import errno
import fcntl
import os
import pty
import selectors
import signal
import struct
import subprocess
import sys
import termios
import time
import unittest


FIXTURE = sys.argv.pop(1)
QUERY = b"\x1b[c"
DA1 = b"\x1b[?1;2c"
READY = b"fixture:ready\n"
IN_HANDLER = b"fixture:in-handler\n"


class Session:
    def __init__(self):
        self.master, self.slave = pty.openpty()
        self.selector = selectors.DefaultSelector()
        self.output = {"terminal": bytearray(), "stderr": bytearray()}
        self.closed = set()
        self.deadline = time.monotonic() + 5
        self.child = None

    def start(self):
        fcntl.ioctl(self.slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
        slave_path = os.ttyname(self.slave)

        def acquire_terminal():
            os.setsid()
            fd = os.open(slave_path, os.O_RDWR | os.O_NOCTTY)
            try:
                fcntl.ioctl(fd, termios.TIOCSCTTY, 0)
            finally:
                os.close(fd)
            # Observe App's reaction to the hung-up descriptor.
            signal.signal(signal.SIGHUP, signal.SIG_IGN)

        self.child = subprocess.Popen(
            [FIXTURE], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE, preexec_fn=acquire_terminal,
            env={**os.environ, "TERM": "xterm"},
        )
        self.selector.register(self.master, selectors.EVENT_READ, "terminal")
        self.selector.register(self.child.stderr, selectors.EVENT_READ, "stderr")

    def wait_for(self, channel, marker):
        while marker not in self.output[channel]:
            if channel in self.closed or not self.pump():
                raise AssertionError(f"waiting for {marker!r}: {self.output!r}")

    def pump(self):
        events = self.selector.select(max(0, self.deadline - time.monotonic()))
        for key, _ in events:
            try:
                data = os.read(key.fd, 4096)
            except OSError as err:
                if key.data != "terminal" or err.errno != errno.EIO:
                    raise
                data = b""
            if data:
                self.output[key.data].extend(data)
            else:
                self.selector.unregister(key.fileobj)
                self.closed.add(key.data)
        return bool(events)

    def hangup(self):
        self.selector.unregister(self.master)
        os.close(self.master)
        self.master = None

    def close(self):
        if self.child is not None:
            if self.child.poll() is None:
                self.child.kill()
                self.child.wait(timeout=5)
            self.child.stdin.close()
            self.child.stderr.close()
        self.selector.close()
        if self.master is not None:
            os.close(self.master)
        os.close(self.slave)


class AppPtyTests(unittest.TestCase):
    def setUp(self):
        self.session = Session()
        self.addCleanup(self.session.close)
        self.original_termios = termios.tcgetattr(self.session.slave)
        self.session.start()
        # Withhold the DA1 reply until the scenario chooses to finish startup.
        self.session.wait_for("terminal", QUERY)

    def finish_startup(self):
        os.write(self.session.master, DA1)
        self.session.wait_for("stderr", READY)

        # Wait for the first render so idle hangup exercises input EOF,
        # after the initial resize and render have reached the terminal.
        self.session.wait_for("terminal", b"\x1b[?2026l")

    def assert_result(self, expected, check_termios=False):
        session = self.session
        session.wait_for("stderr", b"fixture:deinit-complete\n")
        session.wait_for("stderr", b"fixture:result:" + expected + b"\n")
        if check_termios:
            self.assertEqual(termios.tcgetattr(session.slave), self.original_termios)
            session.child.stdin.write(b"g")
            session.child.stdin.flush()
        self.assertEqual(session.child.wait(timeout=5), 0, session.output)
        session.output["stderr"].extend(session.child.stderr.read())
        if expected == b"ok":
            diagnostics = [line for line in session.output["stderr"].splitlines()
                           if line.startswith((b"error", b"warning"))]
            self.assertEqual(diagnostics, [])

    def test_hangup_during_startup(self):
        self.session.hangup()
        self.assert_result(b"ok")
        self.assertNotIn(READY, self.session.output["stderr"])

    def test_hangup_while_waiting_for_input(self):
        self.finish_startup()
        self.session.hangup()
        self.assert_result(b"ok")

    def assert_after_hangup(self, key, expected):
        self.finish_startup()
        os.write(self.session.master, key)
        self.session.wait_for("stderr", IN_HANDLER)
        self.session.hangup()
        self.session.child.stdin.write(b"g")
        self.session.child.stdin.flush()
        self.assert_result(expected)

    def test_hangup_before_title_output(self):
        self.assert_after_hangup(b"w", b"ok")

    def test_widget_write_failure_propagates(self):
        self.assert_after_hangup(b"e", b"WriteFailed")

    def test_widget_input_output_error_propagates(self):
        self.assert_after_hangup(b"i", b"InputOutput")

    def test_widget_eof_propagates(self):
        self.assert_after_hangup(b"o", b"EndOfStream")

    def test_hangup_during_normal_quit_cleanup(self):
        self.assert_after_hangup(b"x", b"ok")

    def test_widget_disconnect_error_propagates(self):
        self.assert_after_hangup(b"d", b"TerminalDisconnected")

    def test_clean_exit_restores_termios(self):
        self.finish_startup()
        self.assertNotEqual(termios.tcgetattr(self.session.slave), self.original_termios)
        os.write(self.session.master, b"q")
        self.assert_result(b"ok", check_termios=True)


if __name__ == "__main__":
    unittest.main(verbosity=2)
