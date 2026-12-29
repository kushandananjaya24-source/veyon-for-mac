# SPDX-License-Identifier: GPL-2.0-or-later
#
# Tests the built app with a simulated Veyon Master. Runs on macOS:
#   python3 tests/test_app.py build/root/Applications/VeyonMac.app/Contents/MacOS/VeyonMac
#
# Needs build/test_client, see .github/workflows/build.yml. Uses openssl for the keys.

import os
import plistlib
import socket
import struct
import subprocess
import sys
import tempfile
import time
import unittest
import zlib

import veyon_messages as vm

APP = None
PORT = 21100
WIDTH, HEIGHT = 330, 200


def openssl(*arguments, data=None):
    return subprocess.run(["openssl"] + list(arguments), input=data, check=True,
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL).stdout


def expected_picture(step):
    rows = []
    for y in range(HEIGHT):
        row = [0x336699 if x < 128 else ((x * 3 & 255) << 16 | y << 8 | ((x ^ y) & 0x1FF))
               for x in range(WIDTH)]
        if 70 <= y < 90:
            row[step * 64:step * 64 + 20] = [0xFF0000] * 20
        rows.append(row)
    return rows


class Master:
    """The steps of handleSecTypeVeyon() in Veyon's core/src/VeyonConnection.cpp."""

    def __init__(self):
        self.sock = socket.create_connection(("127.0.0.1", PORT), timeout=10)
        self.inflate = zlib.decompressobj()
        self.picture = [[None] * WIDTH for _ in range(HEIGHT)]
        self.messages = []

    def login(self, key, name="teacher"):
        assert vm.recv_exact(self.sock, 12) == b"RFB 003.008\n"
        self.sock.sendall(b"RFB 003.008\n")
        assert vm.recv_exact(self.sock, 2) == bytes([1, 40])
        self.sock.sendall(bytes([40]))
        message = vm.recv_message(self.sock, 65536)
        assert [message.read(), message.read()] == [1, 3]
        self.sock.sendall(vm.pack_message(3, "teacher"))
        assert vm.recv_exact(self.sock, 4) == b"\0\0\0\0"
        challenge = vm.recv_message(self.sock, 65536).read()
        assert len(challenge) == 128
        signature = openssl("dgst", "-sha512", "-sign", key, data=challenge)
        self.sock.sendall(vm.pack_message(name, signature))
        return self

    def finish(self):
        assert vm.recv_exact(self.sock, 4) == b"\0\0\0\0"
        self.sock.sendall(b"\1")
        head = vm.recv_exact(self.sock, 24)
        assert struct.unpack(">HH", head[:4]) == (WIDTH, HEIGHT)
        assert vm.recv_exact(self.sock, struct.unpack(">I", head[20:])[0]) == b"Mac"
        return self

    def closed(self):
        try:
            return self.sock.recv(1) == b""
        except ConnectionError:
            return True

    def encodings(self, *values):
        self.sock.sendall(struct.pack(">BxH%di" % len(values), 2, len(values), *values))

    def request(self, incremental):
        self.sock.sendall(struct.pack(">BBHHHH", 3, incremental, 0, 0, WIDTH, HEIGHT))

    def send(self, feature, command=0, arguments=None):
        self.sock.sendall(bytes([41]) + vm.pack_message(feature, command, arguments or {}))

    def next(self):
        """Handle one message. Return its feature, or the number of updated rectangles."""
        kind = vm.recv_exact(self.sock, 1)[0]
        if kind == 41:
            message = vm.recv_message(self.sock, 1 << 20)
            entry = message.read(), message.read(), message.read()
            self.messages.append(entry)
            return entry[0]
        assert kind == 0, kind
        count = struct.unpack(">xH", vm.recv_exact(self.sock, 3))[0]
        for _ in range(count):
            x, y, w, h, encoding = struct.unpack(">HHHHi", vm.recv_exact(self.sock, 12))
            if encoding == 0:
                self.draw(x, y, w, h, vm.recv_exact(self.sock, w * h * 4), 4)
            else:
                assert encoding == 16, encoding
                size = struct.unpack(">I", vm.recv_exact(self.sock, 4))[0]
                self.draw_zrle(x, y, w, h, self.inflate.decompress(vm.recv_exact(self.sock, size)))
        return count

    def draw(self, x, y, w, h, data, size):
        for row in range(h):
            for column in range(w):
                at = (row * w + column) * size
                self.picture[y + row][x + column] = int.from_bytes(data[at:at + 3], "little")

    def draw_zrle(self, x, y, w, h, data):
        at = 0
        for ty in range(y, y + h, 64):
            for tx in range(x, x + w, 64):
                tw, th = min(64, x + w - tx), min(64, y + h - ty)
                kind = data[at]
                at += 1
                if kind == 1:
                    self.draw(tx, ty, tw, th, data[at:at + 3] * (tw * th), 3)
                    at += 3
                else:
                    assert kind == 0, kind
                    self.draw(tx, ty, tw, th, data[at:at + tw * th * 3], 3)
                    at += tw * th * 3
        assert at == len(data), (at, len(data))

    def wait_for(self, what):
        while True:
            result = self.next()
            if result == what:
                return self.messages[-1][2]

    def next_update(self):
        while True:
            result = self.next()
            if isinstance(result, int):
                return result


class AppTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.folder = tempfile.TemporaryDirectory()
        cls.key = os.path.join(cls.folder.name, "private.pem")
        cls.other = os.path.join(cls.folder.name, "other.pem")
        for path in (cls.key, cls.other):
            openssl("genrsa", "-out", path, "4096")
        public = openssl("rsa", "-in", cls.key, "-pubout").decode()

        # wrong key files must be refused, and the right one accepted
        settings = os.path.join(cls.folder.name, "settings.plist")
        with open(settings, "wb") as file:
            plistlib.dump({"keyName": "teacher", "publicKey": public, "masters": ["localhost"],
                           "controlIsCommand": True}, file)
        cls.log = open(os.path.join(cls.folder.name, "log"), "w+")
        cls.app = subprocess.Popen([APP, "--test", str(PORT), settings], stderr=cls.log)
        for _ in range(100):
            try:
                socket.create_connection(("127.0.0.1", PORT), timeout=1).close()
                break
            except OSError:
                time.sleep(0.1)

    @classmethod
    def tearDownClass(cls):
        cls.app.terminate()
        cls.app.wait()
        cls.log.close()
        cls.folder.cleanup()

    def tearDown(self):
        self.assertIsNone(self.app.poll(), "the app has crashed")

    def connected(self):
        master = Master().login(self.key).finish()
        self.addCleanup(master.sock.close)
        return master

    def logged(self, *lines):
        for _ in range(30):
            with open(self.log.name) as file:
                text = file.read()
            if all(line in text for line in lines):
                return
            time.sleep(0.1)
        self.fail("missing %r in:\n%s" % (lines, text))

    def test_wrong_key(self):
        self.assertTrue(Master().login(self.other).closed())
        # the name of the key does not matter, only the key itself
        master = Master().login(self.key, "another-name").finish()
        master.sock.close()
        # five wrong logins block this address, a right one starts the count again
        for _ in range(4):
            self.assertTrue(Master().login(self.other).closed())
        self.connected()

    def test_other_pc_is_refused(self):
        with open(os.path.join(self.folder.name, "settings.plist"), "rb") as file:
            settings = plistlib.load(file)
        settings["masters"] = ["192.0.2.1", "no-such-pc"]
        path = os.path.join(self.folder.name, "refuse.plist")
        with open(path, "wb") as file:
            plistlib.dump(settings, file)
        app = subprocess.Popen([APP, "--test", str(PORT + 1), path], stderr=subprocess.DEVNULL)
        try:
            time.sleep(3)
            with socket.create_connection(("127.0.0.1", PORT + 1), timeout=40) as sock:
                self.assertEqual(sock.recv(12), b"")
            self.assertIsNone(app.poll())
        finally:
            app.terminate()
            app.wait()

    def test_veyon_library(self):
        """The network library of the real Veyon Master, with both of its quality settings."""
        marker = os.path.join(self.folder.name, "settings.plist.small")
        for encodings in ("zrle ultra copyrect hextile zlib corre rre raw", "tight zywrle zrle ultra", "raw"):
            result = subprocess.run(["build/test_client", str(PORT), self.key, encodings, marker],
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=120)
            print(result.stdout.decode().strip())
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def choose(self, path, name):
        """Start the app as if the user had chosen this key. Return its settings and messages."""
        settings = os.path.join(self.folder.name, name + ".plist")
        log = os.path.join(self.folder.name, name + ".log")
        with open(log, "w") as file:
            app = subprocess.Popen([APP, "--test", str(PORT + 2), settings, path], stderr=file)
        try:
            for _ in range(40):  # some test machines are slow
                time.sleep(0.5)
                if os.path.exists(settings) or os.path.getsize(log):
                    break
            time.sleep(2)
            self.assertIsNone(app.poll())
            if os.path.exists(settings):  # and it works at once
                with socket.create_connection(("127.0.0.1", PORT + 2), timeout=10) as sock:
                    self.assertEqual(vm.recv_exact(sock, 12), b"RFB 003.008\n")
        finally:
            app.terminate()
            app.wait()
        saved = None
        if os.path.exists(settings):
            self.assertEqual((os.stat(settings).st_uid, os.stat(settings).st_mode & 0o777), (0, 0o644))
            with open(settings, "rb") as file:
                saved = plistlib.load(file)
        with open(log) as file:
            return saved, file.read()

    def test_choose_key(self):
        public = openssl("rsa", "-in", self.key, "-pubout").decode()
        stick = os.path.join(self.folder.name, "USB stick")
        os.makedirs(os.path.join(stick, "teacher"))
        with open(os.path.join(stick, "teacher", "key"), "w", newline="") as file:
            file.write(public.replace("\n", "\r\n"))
        for name, path in (("file", "teacher/key"), ("folder", "teacher"), ("stick", "")):
            saved, log = self.choose(os.path.join(stick, path), name)
            self.assertIsNotNone(saved, log)
            self.assertEqual(saved["publicKey"].split(), public.split())

        # mistakes that people make
        os.makedirs(os.path.join(stick, "private"))
        with open(self.key) as source, open(os.path.join(stick, "private", "key"), "w") as file:
            file.write(source.read())
        with open(os.path.join(stick, "letter.txt"), "w") as file:
            file.write("Dear teacher")
        for name, path, message in (
                ("private", "private", "PRIVATE key"),
                ("two", "", "more than one key"),
                ("wrong", "letter.txt", "not a Veyon public key"),
                ("none", "missing", "not a Veyon public key")):
            saved, log = self.choose(os.path.join(stick, path), name)
            self.assertIsNone(saved)
            self.assertIn(message, log)

    def test_lost_connection_releases_the_mouse(self):
        master = self.connected()
        master.sock.sendall(struct.pack(">BBHH", 5, 1, 33, 44))
        self.logged("MOUSE 1 33 44 0 1")
        master.sock.close()
        self.logged("MOUSE 2 33 44 0 1")

    def test_master_without_key(self):
        """Veyon Master stays silent if it is set to user name and password."""
        with socket.create_connection(("127.0.0.1", PORT), timeout=25) as sock:
            vm.recv_exact(sock, 12)
            sock.sendall(b"RFB 003.008\n")
            vm.recv_exact(sock, 2)
            sock.sendall(bytes([40]))
            vm.recv_message(sock, 65536)
            sock.sendall(vm.pack_message(3, "teacher"))
            vm.recv_exact(sock, 4)
            vm.recv_message(sock, 65536)
            self.assertEqual(sock.recv(1), b"")
        self.logged("did not send a key")

    def memory(self):
        return int(subprocess.run(["ps", "-o", "rss=", "-p", str(self.app.pid)],
                                  stdout=subprocess.PIPE).stdout) // 1024

    def test_many_connections(self):
        def visit():
            master = Master().login(self.key).finish()
            master.encodings(16)
            master.request(0)
            master.next_update()
            return master
        for _ in range(10):
            visit().sock.close()
        before = self.memory()
        for _ in range(100):
            visit().sock.close()
        masters = [visit() for _ in range(8)]  # and several at the same time
        for master in masters:
            master.send(vm.MONITORING)
            master.wait_for(vm.MONITORING)
            master.sock.close()
        time.sleep(1)
        after = self.memory()
        print("memory: %d MB, after 108 connections %d MB" % (before, after))
        self.assertLess(after - before, 30)

    def test_information(self):
        master = self.connected()
        self.assertEqual(master.wait_for(vm.USER_INFO)["0"], os.environ.get("USER", ""))
        self.assertEqual(master.wait_for(vm.SCREENS)["3"][0]["geometry"], (0, 0, WIDTH, HEIGHT))
        master.send(vm.APP_VERSION)
        self.assertEqual(master.wait_for(vm.APP_VERSION), {"5": 8})
        master.send(vm.MONITORING)
        master.wait_for(vm.MONITORING)

    def check_picture(self, *encodings):
        master = self.connected()
        master.encodings(*encodings)
        master.request(0)
        master.next_update()
        self.assertIn(master.picture, [expected_picture(step) for step in range(4)])
        for _ in range(3):  # only the changed parts arrive now
            master.request(1)
            self.assertLess(master.next_update(), 5)
            self.assertIn(master.picture, [expected_picture(step) for step in range(4)])

    def test_compressed_picture(self):
        self.check_picture(7, 17, 16, 9, 0, -223)

    def test_raw_picture(self):
        self.check_picture(0)

    def test_picture_and_replies_do_not_mix(self):
        master = self.connected()
        master.encodings(16)
        for _ in range(20):
            master.request(0)
            master.send(vm.MONITORING)
        pings = updates = 0
        while pings < 20 or not updates:
            result = master.next()
            pings += result == vm.MONITORING
            updates += isinstance(result, int)

    def test_input(self):
        master = self.connected()

        def key(symbol):
            for down in (1, 0):
                master.sock.sendall(struct.pack(">BBxxI", 4, down, symbol))
        key(0xFF0D)                                                 # Return
        master.sock.sendall(struct.pack(">BBxxI", 4, 1, 0xFFE3))    # Ctrl + C
        key(0x63)
        master.sock.sendall(struct.pack(">BBxxI", 4, 0, 0xFFE3))
        key(0x41)                                                   # A
        for buttons in (0, 1, 0, 1, 0):                             # double click
            master.sock.sendall(struct.pack(">BBHH", 5, buttons, 10, 20))
        self.logged("KEY 36 1 0 0", "KEY 55 1 100000 0", "KEY 8 1 100000 0", "KEY 0 1 20000 0",
                    "MOUSE 5 10 20 0 0", "MOUSE 1 10 20 0 1", "MOUSE 1 10 20 0 2")

    def test_features(self):
        master = self.connected()
        master.wait_for(vm.SCREENS)
        master.send(vm.INPUT_LOCK, 0)
        self.assertEqual(master.wait_for(vm.ACTIVE_FEATURES), {"0": ["{%s}" % vm.INPUT_LOCK]})
        master.send(vm.INPUT_LOCK, 1)
        self.assertEqual(master.wait_for(vm.ACTIVE_FEATURES), {"0": []})
        master.send(vm.TEXT_MESSAGE, 0, {"0": "<style>p{}</style><p>Page 5 &lt; 6</p>", "1": 1, "2": ""})
        master.send(vm.REBOOT)
        master.send(vm.POWER_DOWN)
        self.logged("LOCK 2", "LOCK 0", "MESSAGE Message from teacher|Page 5 < 6", "POWER R", "POWER S")

    def test_garbage(self):
        for data in (b"\0" * 100, b"RFB 003.008\n\x28" + b"\xff" * 100,
                     b"RFB 003.008\n\x28\0\0\0\x05\0\0\0\x09\0"):
            with socket.create_connection(("127.0.0.1", PORT), timeout=5) as sock:
                sock.sendall(data)
                try:
                    while sock.recv(1000):
                        pass
                except (ConnectionError, socket.timeout):
                    pass


if __name__ == "__main__":
    APP = sys.argv.pop(1)
    unittest.main(verbosity=2)
