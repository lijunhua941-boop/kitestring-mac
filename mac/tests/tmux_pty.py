#!/usr/bin/env python3
"""Real tmux + PTYs; no SSH, GUI, user installation or third-party modules.

Run after building vibe-host: python3 mac/tests/tmux_pty.py -v
VT_TEST_CONFIG optionally supplies a mutated config for regression sensitivity checks.
"""
import errno
import fcntl
import json
import os
from pathlib import Path
import pty
import select
import shlex
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time
import tty
import unittest

# The assertions read the helper's Chinese messages: pin its language (it otherwise follows
# LANG, and on a Mac whose shell is in English every message came back in English).
os.environ['VIBETERM_LANG'] = 'zh-Hans'

LIVE = b"\x1b[57300~"
UP = b"\x1b[<64;2;2M"
DOWN = b"\x1b[<65;2;2M"
REPO = Path(__file__).resolve().parents[2]
# tmux itself re-sends cursor visibility/blink modes (hide, blink off, show) to a client whose
# tmux started right after its PTY opened, when another client attaches; reproduced with plain
# tmux and no vibe-host (2026-10-09). No clear, movement or content: not a redraw.
CURSOR_MODES = (b"\x1b[?25l", b"\x1b[?25h", b"\x1b[?12l", b"\x1b[?12h")

def without_cursor_modes(data):
    for sequence in CURSOR_MODES:
        data = data.replace(sequence, b"")
    return data

def prewarm(path):
    """macOS assesses a freshly written executable on its first exec (0.4-6 s observed); run each
    fixture once with an argument every fixture rejects, so the helper's own 2-second launch
    deadlines measure the fixture, not the system's first-run scan."""
    import subprocess as _sp
    try: _sp.run([str(path), '--prewarm'], capture_output=True, timeout=30)
    except Exception: pass

HOST = REPO / "mac/.build/debug/vibe-host"
# scripts/test_mac.sh passes VT_TEST_TMUX to run against another tmux build (e.g. the bundled one).
TMUX = os.environ.get("VT_TEST_TMUX") or "/opt/homebrew/bin/tmux"


def agent():
    """A raw-mode application: record exactly what tmux delivers, including escapes."""
    tty.setraw(0)
    path = Path(os.environ["VT_TEST_RECEIVED"]) / os.environ["TMUX_PANE"]
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    os.write(1, b"".join(b"history row %03d\r\n" % n for n in range(240)))
    while True:
        data = os.read(0, 4096)
        if not data:
            break
        os.write(fd, data)
        if b"\x01" in data:  # application requests SGR mouse tracking
            os.write(1, b"\x1b[?1000h\x1b[?1006h")
        if b"\x02" in data:
            os.write(1, b"\x1b[?1049h")
        if b"\x03" in data:
            os.write(1, b"\x1b[?1000l\x1b[?1006l\x1b[?1049l")


class Client:
    def __init__(self, fixture, size, args=None, env=None):
        self.master, slave = pty.openpty()
        self.output = bytearray()
        self.resize(*size)
        # A genuine terminal session, not tmux's control mode or send-keys injection.
        def controlling_terminal():
            os.setsid()
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)
        try:
            self.process = subprocess.Popen(
                [str(HOST), *(args or ["attach-id", fixture.session["id"]])],
                env=dict(fixture.env, **(env or {})), stdin=slave, stdout=slave, stderr=slave,
                preexec_fn=controlling_terminal)
        except BaseException:
            os.close(self.master)
            raise
        finally:
            os.close(slave)
        fixture.clients.append(self)

    def resize(self, cols, rows):
        fcntl.ioctl(self.master, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))

    def send(self, data):
        os.write(self.master, data)

    def drain(self):
        while self.master >= 0 and select.select([self.master], [], [], 0)[0]:
            try:
                data = os.read(self.master, 65536)
            except OSError as error:
                if error.errno == errno.EIO:
                    break
                raise
            if not data:
                break
            self.output.extend(data)

    def close(self):
        if self.master >= 0:
            os.close(self.master)
            self.master = -1
        try:
            self.process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait(timeout=3)


class TmuxPTY(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix="vt-pty-", dir="/tmp")
        self.root = Path(self.directory.name)
        self.clients = []
        self.addCleanup(self.cleanup)
        self.home = self.root / "h"
        self.config = self.home / ".local/share/vibeterm/tmux.conf"
        self.config.parent.mkdir(parents=True)
        # Read the installer payload itself (vibe-host install writes it, 0.11.0+), so reverting
        # its config fails these tests.
        config = subprocess.run([str(HOST), "install", "--print-tmux-conf"], check=True,
                                capture_output=True, text=True).stdout
        if os.environ.get("VT_TEST_CONFIG"):
            config = Path(os.environ["VT_TEST_CONFIG"]).read_text()
        self.config.write_text(config)
        self.socket = str(self.root / "s")
        self.env = dict(os.environ, HOME=str(self.home), TERM="xterm-256color",
                        VIBETERM_STATE_DIR=str(self.root / "state"),
                        VIBETERM_TMUX_SOCKET=self.socket, VIBETERM_TMUX_BIN=TMUX,
                        VIBETERM_AUTHORIZED_KEYS=str(self.home / ".ssh/authorized_keys"),
                        # This test also exercises install without --prefix-home to reload
                        # the live isolated server. Never contact real System Events there.
                        VIBETERM_OSASCRIPT="/usr/bin/true",
                        VT_TEST_RECEIVED=str(self.root), VIBETERM_AUTH_PROBE_SHELL="/bin/false")
        for key in ("TMUX", "SSH_CONNECTION", "VIBETERM_GATE_DRYRUN"):
            self.env.pop(key, None)
        wrapper = self.root / "agent"
        wrapper.write_text("#!/bin/sh\n[ \"$1\" = --prewarm ] && exit 0\nexec " + shlex.join([sys.executable, str(Path(__file__).resolve()), "--agent"]) + "\n")
        wrapper.chmod(0o700); prewarm(wrapper)
        self.env["VIBETERM_AGENT_OVERRIDE_shell"] = str(wrapper)
        self.session = self.rpc("create", {"agent": "shell", "allow_background_server": True}, "pty-create")
        self.name = "vt-" + self.session["id"].replace("-", "")
        self.target = "=" + self.name + ":0.0"
        self.pane = self.value("#{pane_id}")
        self.wait(lambda: (self.root / self.pane).exists() and int(self.value("#{history_size}")) > 100,
                  "raw application ready")

    def cleanup(self):
        for client in self.clients:
            client.close()
        if hasattr(self, "socket"):
            self.tm("kill-server", check=False)
        # Size hooks (run-shell -b) started by the last detaches may still be finishing.
        for _ in range(100):
            try:
                self.directory.cleanup()
                return
            except OSError:
                time.sleep(0.05)
        self.directory.cleanup()

    def call(self, args, **kwargs):
        return subprocess.run([str(a) for a in args], env=self.env, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, timeout=20, **kwargs)

    def tm(self, *args, check=True):
        result = self.call([TMUX, "-u", "-S", self.socket, "-f", self.config, *args])
        if check:
            self.assertEqual(result.returncode, 0, result.stderr.decode(errors="replace"))
        return result.stdout.decode().rstrip("\n")

    def response(self, op, params=None, request_id=None):
        request = {"v": 1, "op": op, "params": params or {}}
        if request_id:
            request["request_id"] = request_id
        result = self.call([HOST, "rpc"], input=json.dumps(request).encode())
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def rpc(self, op, params=None, request_id=None):
        response = self.response(op, params, request_id)
        self.assertTrue(response["ok"], response)
        return response["result"]

    def value(self, fmt, target=None):
        return self.tm("display-message", "-p", "-t", target or self.target, fmt)

    def wait(self, predicate, label):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            for client in self.clients:
                client.drain()
            if predicate():
                return
            time.sleep(0.02)
        self.fail(label + "; client output tails=" + repr([bytes(c.output[-150:]) for c in self.clients]))

    def settled(self):
        # Negative assertions need a quiet interval after input has reached tmux.
        for _ in range(10):
            for client in self.clients:
                client.drain()
            time.sleep(0.02)

    def received(self, pane=None):
        path = self.root / (pane or self.pane)
        return path.read_bytes() if path.exists() else b""

    def attach(self, size=(80, 24), args=None, env=None):
        before = self.attached_total()
        client = Client(self, size, args, env)
        self.wait(lambda: self.attached_total() == before + 1, "PTY attached")
        self.settled()
        return client

    def attached_total(self):
        listing = self.tm("list-clients", "-F", "#{client_tty}", check=False)
        return len([line for line in listing.splitlines() if line])

    def size(self, target=None):
        return self.value("#{window_width}x#{window_height}", target)

    def flags(self, client):
        rows = self.tm("list-clients", "-F", "#{client_pid} #{client_flags}").splitlines()
        return next((r.split(" ", 1)[1] for r in rows if r.split(" ", 1)[0] == str(client.process.pid)), "")

    def mac(self, size, number=None):
        return self.attach(size, ["attach", str(number or self.session["number"])])

    def phone(self, size, connection=None, session=None):
        env = {"SSH_CONNECTION": connection} if connection else None
        return self.attach(size, ["attach-id", (session or self.session)["id"]], env)

    def test_phone_sizes_its_session_over_a_smaller_mac_window(self):
        # The device report: a 48-column Mac window (vibeterm show) left open pinned the session,
        # so the 49-column phone showed a border column, and dots over half the screen in landscape.
        mac = self.mac((48, 46))
        self.wait(lambda: self.size() == "48x46", "Mac window alone sizes the session")
        phone = self.phone((49, 46))
        self.wait(lambda: self.size() == "49x46", "portrait phone fills its screen")
        self.assertIn("ignore-size", self.flags(mac))
        self.assertNotIn("ignore-size", self.flags(phone))
        phone.resize(110, 20)
        self.wait(lambda: self.size() == "110x20", "landscape phone fills its screen")
        for _ in range(3):
            mac.send(b"\x1b[Ia\x1b[O")
            mac.resize(60, 30)
            self.settled()
            self.assertEqual(self.size(), "110x20", "Mac focus, input or resize took the size")
        phone.resize(49, 46)
        self.wait(lambda: self.size() == "49x46", "back to portrait")
        phone.close()
        self.wait(lambda: self.size() == "60x30" and "ignore-size" not in self.flags(mac),
                  "phone gone: the Mac window sizes the session again")
        self.assertEqual(self.value("#{pane_in_mode}"), "0", "size hook output reached the pane")

    def test_mac_window_attaching_to_the_phone_session_never_pins(self):
        phone = self.phone((49, 46))
        self.wait(lambda: self.size() == "49x46", "phone size")
        mac = self.mac((30, 10))
        self.assertIn("ignore-size", self.flags(mac))
        self.settled()
        self.assertEqual(self.size(), "49x46", "a smaller Mac window shrank the phone's session")

    def test_mac_window_and_size_hooks_send_nothing_to_the_phone(self):
        # Sizing must not redraw the phone: set-hook makes tmux redraw every client, so the hooks
        # are set once per server, and an unchanged size changes nothing.
        phone = self.phone((49, 46))
        self.wait(lambda: self.size() == "49x46", "phone size")
        command = "run-shell -b \"exec >/dev/null 2>&1; '%s' size-sync; exit 0\"" % os.path.realpath(HOST)
        for event in ("client-attached", "client-detached", "client-session-changed"):
            self.assertEqual(self.tm("show-hooks", "-g", event + "[80]"), "%s[80] %s" % (event, command))
        time.sleep(0.5)
        self.settled()
        before = len(phone.output)
        mac = self.mac((30, 10))
        time.sleep(0.5)
        mac.close()
        time.sleep(0.5)
        self.settled()
        self.assertEqual(without_cursor_modes(bytes(phone.output[before:])), b"",
                         "a Mac window coming and going redrew the phone")
        self.assertEqual(self.size(), "49x46")

    def wait_long(self, predicate, label, seconds=10):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            for client in self.clients:
                client.drain()
            if predicate():
                return
            time.sleep(0.05)
        self.fail(label)

    def hold_size_lock(self):
        lock = self.root / "state/size/lock"
        lock.parent.mkdir(parents=True, exist_ok=True)
        fd = os.open(lock, os.O_RDWR | os.O_CREAT, 0o600)
        fcntl.flock(fd, fcntl.LOCK_EX)
        return fd

    def test_phone_is_known_even_when_its_sync_cannot_run(self):
        # Review: a sync holding the lock longer than the attach waits must not cost the phone
        # its identity; the next sync sizes by it.
        other = self.rpc("create", {"agent": "shell", "allow_background_server": True}, "pty-create-2")
        self.mac((100, 30), other["number"])
        mac = self.mac((30, 10))
        fd = self.hold_size_lock()
        try:
            phone = self.phone((49, 46))
            time.sleep(2.5)  # the attach-time sync and the attach hook both give up
        finally:
            os.close(fd)
        self.assertEqual(len(list((self.root / "state/size/phones").glob("*.json"))), 1)
        self.mac((80, 24), other["number"])  # any later event
        self.wait(lambda: self.size() == "49x46" and "ignore-size" in self.flags(mac), "phone sizes its session")
        self.assertNotIn("ignore-size", self.flags(phone))

    def test_failed_phone_attach_leaves_no_flags(self):
        # Review: the phone's flags are set before tmux attaches; when that attach fails no tmux
        # hook fires, so a delayed check removes them.
        other = self.rpc("create", {"agent": "shell", "allow_background_server": True}, "pty-create-2")
        self.mac((100, 30), other["number"])  # an unflagged client elsewhere: flags would stick
        mac = self.mac((60, 30))
        failed = self.call([HOST, "attach-id", self.session["id"]], stdin=subprocess.DEVNULL)
        self.assertNotEqual(failed.returncode, 0, "attach without a terminal must fail")
        self.assertIn("ignore-size", self.flags(mac), "flags set before the attach")
        self.wait_long(lambda: "ignore-size" not in self.flags(mac), "delayed check cleared the flag")
        mac.resize(70, 25)
        self.wait(lambda: self.size() == "70x25", "Mac window sizes its session again")

    def test_late_attach_of_an_older_connection_never_takes_over(self):
        # Review: connections are ordered by when they were opened, not by when their attach ran.
        fresh = self.phone((110, 20), "100.64.0.7 50002 100.64.0.1 22")
        self.wait(lambda: self.size() == "110x20", "new connection")
        late = Client(self, (49, 46), ["attach-id", self.session["id"]],
                      {"SSH_CONNECTION": "100.64.0.7 50001 100.64.0.1 22", "VIBETERM_TEST_CONNECTION_OPENED": "1"})
        self.wait(lambda: self.attached_total() == 2, "late attach")
        self.settled()
        self.assertEqual(self.size(), "110x20", "an older connection took the size")
        self.assertIn("ignore-size", self.flags(late))
        self.assertNotIn("ignore-size", self.flags(fresh))

    def test_second_pending_attach_keeps_the_delayed_check(self):
        # Review 2: a failed attach while an earlier failed attach's check is pending must still
        # get its own check.
        other = self.rpc("create", {"agent": "shell", "allow_background_server": True}, "pty-create-2")
        self.mac((100, 30), other["number"])
        mac = self.mac((60, 30))
        check = "sleep 4; exec >/dev/null 2>&1; '%s' size-sync" % os.path.realpath(HOST)
        def checks():
            listing = subprocess.run(["/bin/ps", "-axo", "command"], stdout=subprocess.PIPE).stdout.decode()
            return sum(check in line for line in listing.splitlines())
        def scheduled(n):  # tmux starts the job just after the command returns
            deadline = time.monotonic() + 0.6
            while checks() < n and time.monotonic() < deadline:
                time.sleep(0.02)
            return checks()
        self.call([HOST, "attach-id", self.session["id"]], stdin=subprocess.DEVNULL)
        self.assertEqual(scheduled(1), 1, "first failed attach schedules a check")
        time.sleep(2.8)
        # The flags are already set: this attach changes nothing, yet needs a check of its own
        # (the first one may run while this one is still about to attach).
        self.call([HOST, "attach-id", self.session["id"]], stdin=subprocess.DEVNULL)
        self.assertEqual(scheduled(2), 2, "second failed attach schedules its own check")
        self.wait_long(lambda: "ignore-size" not in self.flags(mac), "flag cleared after both failures", 15)

    def test_newest_connection_is_kept_when_its_sync_cannot_run(self):
        # Review 2: the newest connection must be remembered even if its attach could not sync,
        # so a half-dead older client never sizes the session after the new one leaves.
        stale = self.phone((49, 46), None)
        stale.close()
        self.wait(lambda: self.attached_total() == 0, "reset")
        old = {"SSH_CONNECTION": "100.64.0.7 50001 100.64.0.1 22", "VIBETERM_TEST_CONNECTION_OPENED": "100"}
        new = {"SSH_CONNECTION": "100.64.0.7 50002 100.64.0.1 22", "VIBETERM_TEST_CONNECTION_OPENED": "200"}
        stale = self.attach((49, 46), ["attach-id", self.session["id"]], old)
        mac = self.mac((140, 48))
        fd = self.hold_size_lock()
        try:
            fresh = self.attach((110, 20), ["attach-id", self.session["id"]], new)
            time.sleep(2.5)
        finally:
            os.close(fd)
        fresh.close()
        self.wait(lambda: self.size() == "140x48", "Mac window, not the older connection")
        self.assertIn("ignore-size", self.flags(stale))
        self.assertNotIn("ignore-size", self.flags(mac))

    def test_uninstall_reset_stays_reset(self):
        # Review 2: a sync running after the reset (already started, or a hook) must not put
        # hooks or flags back; reinstalling turns sizing on again.
        self.phone((49, 46))
        mac = self.mac((30, 10))
        self.assertEqual(self.call([HOST, "size-reset"]).returncode, 0)
        self.assertEqual(self.call([HOST, "size-sync"]).returncode, 0)
        late = self.mac((40, 12))
        self.settled()
        hooks = self.tm("show-hooks", "-g").splitlines()
        self.assertIn("client-attached", hooks, "hook put back after reset")
        self.assertNotIn("ignore-size", self.flags(mac))
        self.assertNotIn("ignore-size", self.flags(late))
        self.assertTrue((self.root / "state/size/disabled").exists())

    def install_fixture(self):
        result = self.call(["/bin/sh", REPO / "scripts/install.sh", "--prefix-home", self.home])
        self.assertEqual(result.returncode, 0, result.stderr.decode())
        return result

    def uninstall_fixture(self):
        return self.call(["/bin/sh", REPO / "scripts/uninstall.sh", "--prefix-home", self.home,
                          "--force-keep-sessions"])

    def test_reinstall_restores_connected_phone_without_attach(self):
        self.install_fixture()
        phone = self.phone((49, 46))
        mac = self.mac((30, 10))
        identity = self.value("#{pid}:#{pane_pid}:#{session_created}")
        self.assertEqual(self.uninstall_fixture().returncode, 0)
        self.assertNotIn("ignore-size", self.flags(mac))
        self.install_fixture()
        phone.resize(110, 20)
        self.wait(lambda: self.size() == "110x20", "reinstall restores phone sizing without reattach")
        self.assertEqual(self.attached_total(), 2)
        self.assertEqual(self.value("#{pid}:#{pane_pid}:#{session_created}"), identity)
        self.assertIn("ignore-size", self.flags(mac))
        phone.send(b"reinstalled")
        self.wait(lambda: self.received() == b"reinstalled", "input survives reinstall")
        calls = self.root / "sync-calls"
        wrapper = self.root / "tmux-logged"
        wrapper.write_text("#!/bin/sh\n[ \"$1\" = --prewarm ] && exit 0\nprintf '%s\\n' \"$*\" >> " + shlex.quote(str(calls))
                           + "\nexec " + shlex.quote(TMUX) + " \"$@\"\n")
        wrapper.chmod(0o700); prewarm(wrapper)
        self.env["VIBETERM_TMUX_BIN"] = str(wrapper)
        for _ in range(2):
            self.assertEqual(self.call([self.config.parent / "bin/vibe-host", "size-sync", "--install"]).returncode, 0)
        self.assertNotIn("set-hook", calls.read_text(), "stable hooks must not be installed again")
        self.assertNotIn("select-window", calls.read_text(), "unchanged sizing must not recalculate")

    def test_uninstall_lock_failure_preserves_recovery_and_sessions(self):
        self.install_fixture()
        self.phone((49, 46))
        mac = self.mac((30, 10))
        fd = self.hold_size_lock()
        try:
            result = self.uninstall_fixture()
        finally:
            os.close(fd)
        self.assertNotEqual(result.returncode, 0, "uninstall must report the size lock failure")
        self.assertIn("尺寸".encode(), result.stderr)
        for name in ("bin/vibe-host", "tmux.conf", ".installed-by-vibeterm", "vibeterm-start.command"):
            self.assertTrue((self.config.parent / name).exists(), name)
        self.assertEqual(self.attached_total(), 2)
        self.assertIn("ignore-size", self.flags(mac))
        self.assertEqual(self.uninstall_fixture().returncode, 0, "retry after lock release recovers")
        self.assertNotIn("ignore-size", self.flags(mac))

    def test_legacy_clients_get_reentry_advice_without_identity_guessing(self):
        self.phone((49, 46))
        self.mac((30, 10))
        for record in (self.root / "state/size/phones").glob("*.json"):
            record.unlink()
        result = self.install_fixture()
        self.assertIn("手机重新进入会话".encode(), result.stderr, result.stdout.decode() + result.stderr.decode())
        self.assertEqual(self.size(), "30x10")
        self.assertNotIn("ignore-size", self.tm("list-clients", "-F", "#{client_flags}"))

    def test_uninstall_reset_removes_hooks_and_flags(self):
        phone = self.phone((49, 46))
        mac = self.mac((30, 10))
        self.assertIn("ignore-size", self.flags(mac))
        result = self.call([HOST, "size-reset"])
        self.assertEqual(result.returncode, 0, result.stderr)
        hooks = self.tm("show-hooks", "-g").splitlines()
        for event in ("client-attached", "client-detached", "client-session-changed"):
            self.assertIn(event, hooks, "hook left set")
        self.assertNotIn("ignore-size", self.flags(mac))
        self.wait(lambda: self.size() == "30x10", "plain smallest again")

    def test_stale_phone_connection_never_pins(self):
        # A connection that died silently leaves its tmux client attached (no keepalive on the
        # Mac's sshd); the app reconnects over a new connection, possibly in the other orientation.
        stale = self.phone((49, 46), "100.64.0.7 50001 100.64.0.1 22")
        self.wait(lambda: self.size() == "49x46", "first connection")
        mac = self.mac((140, 48))
        fresh = self.phone((110, 20), "100.64.0.7 50002 100.64.0.1 22")
        self.wait(lambda: self.size() == "110x20", "new connection in landscape fills the screen")
        self.assertIn("ignore-size", self.flags(stale))
        fresh.close()
        # The stale client never owns the size again: the Mac window does.
        self.wait(lambda: self.size() == "140x48", "Mac window, not the stale phone client")
        self.assertIn("ignore-size", self.flags(stale))
        self.assertNotIn("ignore-size", self.flags(mac))

    def test_newest_device_sizes_and_the_other_takes_over_after(self):
        ipad = self.phone((100, 40), "100.64.0.8 50001 100.64.0.1 22")
        iphone = self.phone((49, 46), "100.64.0.7 50001 100.64.0.1 22")
        self.wait(lambda: self.size() == "49x46", "newest device sizes the session")
        iphone.close()
        self.wait(lambda: self.size() == "100x40", "remaining device sizes it again")

    def test_mac_only_session_resizes_while_phone_is_on_another(self):
        other = self.rpc("create", {"agent": "shell", "allow_background_server": True}, "pty-create-2")
        other_target = "=vt-" + other["id"].replace("-", "") + ":0.0"
        self.phone((49, 46))
        self.wait(lambda: self.size() == "49x46", "phone on the first session")
        viewer = self.mac((30, 10))
        window = self.mac((100, 30), other["number"])
        self.wait(lambda: self.size(other_target) == "100x30", "Mac-only session sized by its window")
        self.assertNotIn("ignore-size", self.flags(window))
        window.resize(120, 40)
        self.wait(lambda: self.size(other_target) == "120x40", "Mac-only session follows its window")
        self.assertEqual(self.size(), "49x46")
        self.assertIn("ignore-size", self.flags(viewer))

    def test_smallest_focus_keys_resize_and_detach(self):
        phone = self.attach()
        mac = self.attach((140, 48), ["attach", str(self.session["number"])])
        self.wait(lambda: self.value("#{window_width}x#{window_height}") == "80x24", "smallest initial size")
        for _ in range(4):
            mac.send(b"\x1b[Ia\x1b[O")
            self.settled()
            self.assertEqual(self.value("#{window_width}x#{window_height}"), "80x24", "Mac focus/input stole size")
        self.wait(lambda: self.received() == b"aaaa", "Mac keys delivered without focus bytes")
        phone.resize(70, 20)
        self.wait(lambda: self.value("#{window_width}x#{window_height}") == "70x20", "PTY resize applied")
        phone.close()
        self.wait(lambda: self.value("#{window_width}x#{window_height}") == "140x48", "small client detach restores size")

    def test_wheel_live_exact_bytes_both_key_tables(self):
        phone = self.attach()
        mac = self.attach((140, 48))
        expected = b""
        for table in ("emacs", "vi"):
            self.tm("set-window-option", "-t", self.target, "mode-keys", table)
            phone.send(UP)
            self.wait(lambda: self.value("#{pane_in_mode}:#{scroll_position}") == "1:1", "first wheel is exactly one row")
            phone.send(UP)
            self.wait(lambda: self.value("#{scroll_position}") == "2", "second wheel is exactly one row")
            phone.send(DOWN)
            self.wait(lambda: self.value("#{scroll_position}") == "1", "wheel down is exactly one row")
            phone.send(DOWN)
            self.wait(lambda: self.value("#{pane_in_mode}") == "0", "bottom exits copy-mode")
            for _ in range(5):
                phone.send(UP * 20)
                self.wait(lambda: self.value("#{pane_in_mode}") == "1", "deep copy-mode")
                # One write, rapid alternating client input: catches paste guessing and swallowed keys.
                keys = b"abc\r\x1b[A\x1b[D\x7f"
                phone.send(LIVE + keys + LIVE)
                expected += keys
                self.wait(lambda: self.received() == expected, "LIVE never reaches application; first keys preserved")
                self.assertEqual(self.value("#{pane_in_mode}"), "0")
                mac.send(LIVE + b"Z")
                expected += b"Z"
                self.wait(lambda: self.received() == expected, "LIVE while already live is dropped")
        self.assertNotIn(b"57300", self.received())

    def test_wheel_inactive_pane_mouse_application_and_alternate(self):
        phone = self.attach()
        second = self.tm("split-window", "-d", "-h", "-P", "-F", "#{pane_id}", "-t", self.target,
                         self.env["VIBETERM_AGENT_OVERRIDE_shell"])
        self.wait(lambda: (self.root / second).exists(), "second application ready")
        self.assertEqual(self.value("#{pane_active}"), "1")
        x = int(self.value("#{pane_left}", second)) + 2
        inactive_up = b"\x1b[<64;%d;2M" % x
        inactive_down = b"\x1b[<65;%d;2M" % x
        phone.send(inactive_up)
        self.settled()
        self.assertEqual(self.value("#{pane_in_mode}"), "0", "inactive wheel must not scroll active pane either")
        self.assertEqual(self.value("#{pane_in_mode}", second), "0")
        phone.send(inactive_down + LIVE + b"A")
        self.wait(lambda: self.received() == b"A", "wheel cannot move input focus")
        self.assertEqual(self.value("#{pane_in_mode}", second), "0")
        self.assertEqual(self.received(second), b"")
        phone.send(UP)
        self.wait(lambda: self.value("#{pane_in_mode}") == "1", "active pane scrolls")
        phone.send(LIVE + b"\x01")
        self.wait(lambda: self.value("#{mouse_any_flag}") == "1", "application mouse tracking enabled")
        before = self.received()
        phone.send(UP + DOWN + LIVE + b"B")
        self.wait(lambda: self.received() == before + UP + DOWN + b"B", "application receives SGR mouse, no LIVE")
        self.assertEqual(self.value("#{pane_in_mode}"), "0")
        phone.send(b"\x03")
        self.wait(lambda: self.value("#{mouse_any_flag}") == "0", "mouse reset")
        phone.send(b"\x02")
        self.wait(lambda: self.value("#{alternate_on}") == "1", "alternate screen")
        phone.send(UP + DOWN + LIVE + b"C")
        self.wait(lambda: self.received().endswith(b"C"), "alternate app receives final key")
        self.assertEqual(self.value("#{pane_in_mode}"), "0", "alternate screen must not open history")
        self.assertNotIn(LIVE, self.received())

    def test_running_upgrade_preserves_clients_and_config_is_idempotent(self):
        # Exercise the real installer reload branch with a disposable HOME, including the
        # default socket location it uses. No launchd migration or pairing exists in this HOME.
        default_socket = self.home / ".local/state/vibeterm/tmux/vt.sock"
        default_socket.parent.mkdir(parents=True)
        default_socket.symlink_to(self.socket)
        self.env["PATH"] = "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        install = REPO / "scripts/install.sh"
        first = self.call(["/bin/sh", install, "--prefix-home", self.home])
        self.assertEqual(first.returncode, 0, first.stderr)
        phone = self.attach()
        self.mac((140, 48))
        before = self.value("#{pid}:#{pane_pid}:#{session_created}")
        features = self.tm("show-options", "-s", "terminal-features")
        installed = self.config.parent / "bin/vibe-host"
        inode = installed.stat().st_ino
        backups = sorted((self.config.parent / 'backup').iterdir())
        for _ in range(3):
            upgraded = self.call(["/bin/sh", install])
            self.assertEqual(upgraded.returncode, 0, upgraded.stderr)
            self.assertNotIn("未能重新读取配置", upgraded.stderr.decode())
            self.assertEqual(self.value("#{pid}:#{pane_pid}:#{session_created}"), before)
            self.assertEqual(self.tm("show-options", "-s", "terminal-features"), features)
            self.assertEqual(self.value("#{session_attached}"), "2")
        self.assertEqual(installed.stat().st_ino, inode, "identical install preserves the executable")
        self.assertEqual(sorted((self.config.parent / 'backup').iterdir()), backups)
        # A genuinely different managed helper must still be backed up and replaced atomically.
        old_helper = b'#!/bin/sh\nprintf "0.0.0\\n"\n'
        installed.write_bytes(old_helper)
        with installed.open('rb') as previous:
            upgraded = self.call(["/bin/sh", install])
            self.assertEqual(upgraded.returncode, 0, upgraded.stderr)
            self.assertEqual(previous.read(), old_helper, 'open old inode remains intact')
        self.assertNotEqual(installed.stat().st_ino, inode, "changed binary replaced atomically")
        self.assertTrue(any(p.read_bytes() == old_helper for p in (self.config.parent / 'backup').iterdir()))
        self.assertEqual(self.value("#{pid}:#{pane_pid}:#{session_created}"), before)
        self.assertEqual(self.value("#{session_attached}"), "2")
        self.assertTrue(self.rpc("hello")["native_scroll"])
        self.assertEqual(self.value("#{window_width}x#{window_height}"), "80x24")
        phone.send(UP)
        self.wait(lambda: self.value("#{pane_in_mode}") == "1", "scroll after upgrade")
        phone.send(LIVE + b"upgraded")
        self.wait(lambda: self.received() == b"upgraded", "input after upgrade")

    def test_attach_clears_all_windows_and_live_is_shared(self):
        phone = self.attach()
        other = self.tm("new-window", "-d", "-P", "-F", "#{pane_id}", "-t", "=" + self.name, "/bin/cat")
        for pane in (self.pane, other):
            self.tm("copy-mode", "-t", pane)
        self.assertEqual(self.tm("list-panes", "-s", "-t", "=" + self.name, "-F", "#{pane_in_mode}"), "1\n1")
        self.attach((140, 48))
        self.assertEqual(self.tm("list-panes", "-s", "-t", "=" + self.name, "-F", "#{pane_in_mode}"), "0\n0")
        phone.send(UP)
        self.wait(lambda: self.value("#{pane_in_mode}") == "1", "shared history")
        self.clients[-1].send(LIVE + b"M")
        self.wait(lambda: self.received() == b"M", "Mac LIVE clears phone copy-mode")
        for pane in (self.pane, other):
            self.tm("copy-mode", "-t", pane)
        self.rpc("leave_history", {"id": self.session["id"]})
        self.assertEqual(self.tm("list-panes", "-s", "-t", "=" + self.name, "-F", "#{pane_in_mode}"), "0\n0")

    def test_hello_real_probe_is_batched_and_rejects_session_override(self):
        calls = self.root / "calls"
        wrapper = self.root / "tmux-logged"
        wrapper.write_text("#!/bin/sh\n[ \"$1\" = --prewarm ] && exit 0\nprintf '%s\\n' \"$*\" >> " + shlex.quote(str(calls))
                           + "\nexec " + shlex.quote(TMUX) + " \"$@\"\n")
        wrapper.chmod(0o700); prewarm(wrapper)
        self.env["VIBETERM_TMUX_BIN"] = str(wrapper)
        hello = self.rpc("hello")
        self.assertTrue(hello["native_scroll"])
        # A config with the @vibeterm-config marker (M1) is checked in one probe; an older one
        # needs a second probe for its bindings (the whole key tables).
        marked = "@vibeterm-config" in (self.home / ".local/share/vibeterm/tmux.conf").read_text()
        self.assertEqual(hello.get("tmux_config_marker"), marked)
        commands = calls.read_text().splitlines()
        # 0.16.1 (E-2): the server probe answers with the pid too (`#{pid} #{version}`), so hello
        # no longer starts a tmux client just for `display-message -p #{pid}`: probe, native-scroll
        # probe, `-V` (one more for the bindings of an unmarked config).
        self.assertEqual(len(commands), 3 if marked else 4, commands)
        self.assertEqual(len([c for c in commands if "#{pid} #{version}" in c]), 1, commands)
        self.assertEqual(hello["server"]["pid"], int(self.value("#{pid}")))
        probes = [c for c in commands if "user-keys" in c]
        self.assertEqual(len(probes), 1)
        self.assertIn("-N", probes[0])
        self.assertIn("list-sessions", probes[0])
        self.assertTrue(all("-N" in c for c in commands if "list-keys" in c))
        self.tm("set-option", "-t", self.name, "assume-paste-time", "1")
        self.assertFalse(self.rpc("hello")["native_scroll"])
        self.tm("set-option", "-u", "-t", self.name, "assume-paste-time")
        self.assertTrue(self.rpc("hello")["native_scroll"])
        if marked:
            self.tm("set-option", "-g", "@vibeterm-config", "2")
        else:
            self.tm("unbind-key", "-T", "copy-mode-vi", "User0")
        self.assertFalse(self.rpc("hello")["native_scroll"])

    def logged_tmux(self):
        """VIBETERM_TMUX_BIN → a wrapper that records every tmux invocation of this test's
        helper processes (not the server's hook jobs, which keep the server's environment)."""
        calls = self.root / "calls"
        wrapper = self.root / "tmux-logged"
        wrapper.write_text("#!/bin/sh\n[ \"$1\" = --prewarm ] && exit 0\nprintf '%s\\n' \"$*\" >> " + shlex.quote(str(calls))
                           + "\nexec " + shlex.quote(TMUX) + " \"$@\"\n")
        wrapper.chmod(0o700); prewarm(wrapper)
        self.env["VIBETERM_TMUX_BIN"] = str(wrapper)
        calls.write_text("")
        return calls

    def test_list_on_empty_server_probes_once(self):
        # 0.16.1 (E-2): with no sessions, list used to probe the server and then ask its pid in a
        # second client; the probe's reply carries the pid now: list-panes, probe.
        self.rpc("close", {"id": self.session["id"], "confirm_number": self.session["number"]})
        calls = self.logged_tmux()
        listed = self.rpc("list")
        self.assertEqual(listed["sessions"], [])
        commands = calls.read_text().splitlines()
        self.assertEqual(len(commands), 2, commands)
        self.assertIn("list-panes", commands[0]); self.assertIn("#{pid} #{version}", commands[1])
        origin = json.loads((self.root / "state/server-origin.json").read_text())
        self.assertEqual((listed["server"]["running"], listed["server"]["pid"], listed["server"]["origin"]),
                         (True, origin["server_pid"], "local-terminal"))

    def test_attach_id_two_tmux_clients_before_exec_and_hooks_installed_once(self):
        # 0.16.1 (E-14): before the exec, attach-id lists panes, hooks and clients in one tmux
        # client and runs `copy-mode -q` with the size flags in another: two, not four. E-13: the
        # hooks are set once (the first attach of this server) and the `show-hooks -g` comparison
        # finds them on every later attach, so no attach re-installs them (a set-hook redraws
        # every client, the phone included).
        calls = self.logged_tmux()
        mac = self.mac((140, 48))
        installs = [c for c in calls.read_text().splitlines() if "set-hook" in c]
        self.assertEqual(len(installs), 1, "the first attach installs the hooks once")
        self.assertEqual(self.size(), "140x48")
        for n in range(10):
            calls.write_text("")
            phone = self.phone((80, 24))
            lines = calls.read_text().splitlines()
            pre = lines[:next(i for i, c in enumerate(lines) if "attach-session" in c)]
            self.assertEqual(len(pre), 2, (n, lines))
            self.assertTrue(all(w in pre[0] for w in ("list-panes", "show-hooks", "list-clients")), pre[0])
            self.assertTrue(all(w in pre[1] for w in ("copy-mode", "run-shell")), pre[1])
            self.assertNotIn("set-hook", calls.read_text(), (n, lines))
            self.wait(lambda: self.size() == "80x24", "phone sizes its session")
            phone.close()
            self.wait(lambda: self.attached_total() == 1, "phone detached")
            self.wait(lambda: self.size() == "140x48", "Mac window sizes it again")
        self.assertIsNone(mac.process.poll())

    def test_eight_pending_uploads_do_not_block_terminal_or_rpc(self):
        import hashlib
        phone = self.attach()
        payload = b"u" * (1024 * 1024)
        header = json.dumps(dict(v=1, name="parallel.bin", size=len(payload),
                                 sha256=hashlib.sha256(payload).hexdigest())).encode() + b"\n"
        jobs = []
        def cleanup_uploads():
            for job in jobs:
                if job.poll() is None:
                    job.kill()
                job.communicate(timeout=3)
        self.addCleanup(cleanup_uploads)
        for _ in range(8):
            job = subprocess.Popen([HOST, "put"], env=self.env, stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            jobs.append(job)
            job.stdin.write(header + payload[:1])
            job.stdin.flush()
        self.wait(lambda: len(list((self.root / "state/inbox").rglob("*.part"))) == 8,
                  "eight uploads waiting on independent stdin streams")
        phone.send(UP)
        self.wait(lambda: self.value("#{pane_in_mode}") == "1", "history during uploads")
        phone.send(LIVE + b"typing-during-upload")
        self.wait(lambda: self.received() == b"typing-during-upload", "terminal input during pending uploads")
        self.assertEqual(self.rpc("list")["sessions"][0]["state"], "running")
        paths = []
        for job in jobs:
            output, error = job.communicate(payload[1:], timeout=10)
            self.assertEqual(error, b"")
            response = json.loads(output)
            self.assertTrue(response["ok"], response)
            path = Path(response["result"]["path"])
            self.assertEqual(path.read_bytes(), payload)
            paths.append(path)
        self.assertEqual(len(set(paths)), 8)
        self.assertEqual(self.value("#{window_width}x#{window_height}"), "80x24")

    def test_crash_restart_replay_and_close_while_attached(self):
        phone = self.attach()
        os.kill(int(self.value("#{pid}")), signal.SIGKILL)
        self.wait(lambda: phone.process.poll() is not None, "server crash releases attached client")
        replay = self.rpc("create", {"agent": "shell"}, "pty-create")
        self.assertEqual((replay["id"], replay["state"], replay["replayed"]), (self.session["id"], "gone", True))
        self.assertEqual(self.call([HOST, "attach-id", self.session["id"]]).returncode, 3)
        self.assertFalse(self.rpc("hello")["server"]["running"])
        checks = self.rpc("doctor")["checks"]
        self.assertTrue(any(c["id"] == "server_origin" and "vibeterm start" in c["message"] for c in checks))
        self.tm("new-session", "-d", "-s", self.name, "/bin/cat")
        self.assertEqual(self.rpc("list")["sessions"][0]["state"], "gone", "same-name replacement cannot attach")
        self.assertEqual(self.call([HOST, "attach-id", self.session["id"]]).returncode, 3)
        self.rpc("close", {"id": self.session["id"], "confirm_number": self.session["number"]})
        self.assertEqual(self.response("create", {"agent": "shell", "allow_background_server": True}, "pty-create")["error"]["code"], "session_not_found")
        self.session = self.rpc("create", {"agent": "shell", "allow_background_server": True})
        self.name = "vt-" + self.session["id"].replace("-", "")
        self.target = "=" + self.name + ":0.0"
        phone.close()
        new_phone = self.attach()
        closed = self.call([HOST, "close", str(self.session["number"])], input=(str(self.session["number"]) + "\n").encode())
        self.assertEqual(closed.returncode, 0, closed.stderr)
        self.wait(lambda: new_phone.process.poll() is not None, "local close detaches phone")
        self.assertEqual(self.rpc("list")["sessions"], [])

    def test_agent_exit_crash_and_new_session_after_update(self):
        phone = self.attach()
        os.kill(self.session["pane_pid"], signal.SIGTERM)
        self.wait(lambda: self.value("#{pane_dead}") == "1", "agent exit retained")
        self.assertEqual(self.rpc("list")["sessions"][0]["state"], "exited")
        self.assertIsNone(phone.process.poll(), "agent exit should keep final screen attached")
        self.assertIn("history row", self.rpc("history", {"id": self.session["id"]})["text"])
        replacement = self.rpc("create", {"agent": "shell"})
        self.assertGreater(replacement["number"], self.session["number"])
        os.kill(replacement["pane_pid"], signal.SIGKILL)
        target = "=vt-" + replacement["id"].replace("-", "") + ":0.0"
        self.wait(lambda: self.value("#{pane_dead}", target) == "1", "agent crash retained")
        self.assertEqual([s["state"] for s in self.rpc("list")["sessions"]], ["exited", "exited"])


if __name__ == "__main__":
    if "--agent" in sys.argv:
        agent()
    else:
        unittest.main()
