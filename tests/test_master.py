# SPDX-License-Identifier: GPL-2.0-or-later
#
# Tests the Master app with the client app in its test mode. Runs on macOS:
#   python3 tests/test_master.py <client executable> <master executable>
#
# It also plays what the original Veyon for Windows sent (tests/real-veyon/record.py).
# .github/workflows/real-veyon.yml tests it with the original Veyon itself.

import base64
import hashlib
import json
import os
import plistlib
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import zlib

import test_app
import veyon_messages as vm

CLIENT = MASTER = None
PORT = 21200


class Player:
    """Sends the same bytes to everybody who connects, and keeps the answers."""

    def __init__(self, data):
        self.data, self.answers = data, []
        self.listener = socket.create_server(("127.0.0.1", 0))
        self.address = "127.0.0.1:%d" % self.listener.getsockname()[1]
        threading.Thread(target=self.accept, daemon=True).start()

    def accept(self):
        while True:
            try:
                sock = self.listener.accept()[0]
            except OSError:
                return
            threading.Thread(target=self.serve, args=(sock,), daemon=True).start()

    def serve(self, sock):
        answer = bytearray()
        self.answers.append(answer)
        threading.Thread(target=self.send, args=(sock,), daemon=True).start()
        try:
            while True:
                data = sock.recv(65536)
                if not data:
                    break
                answer += data
        except OSError:
            pass

    def send(self, sock):
        try:
            sock.sendall(self.data)
        except OSError:
            pass


class Bytes:
    """Lets veyon_messages read from bytes instead of a socket."""

    def __init__(self, data):
        self.data, self.at = bytes(data), 0

    def recv(self, count):
        self.at += count
        return self.data[self.at - count:self.at]


def recording():
    folder = os.path.join(os.path.dirname(os.path.abspath(__file__)), "real-veyon")
    with open(folder + "/recording.bin", "rb") as file:
        data = file.read()
    with open(folder + "/recording.json") as file:
        return data, json.load(file)


def rgb(bgrx):
    result = bytearray(len(bgrx) // 4 * 3)
    result[0::3], result[1::3], result[2::3] = bgrx[2::4], bgrx[1::4], bgrx[0::4]
    return bytes(result)


class MasterTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temporary = tempfile.TemporaryDirectory()
        cls.folder = cls.temporary.name
        os.makedirs(cls.folder + "/private/teacher")
        cls.key = cls.folder + "/private/teacher/key"
        cls.other = cls.folder + "/other_private_key.pem"
        # both ways to write a private key
        for path, options in ((cls.key, ["genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:4096"]),
                              (cls.other, ["genrsa", "4096"])):
            with open(path, "wb") as file:
                file.write(test_app.openssl(*options))
        public = test_app.openssl("rsa", "-in", cls.key, "-pubout").decode()
        settings = cls.folder + "/settings.plist"
        with open(settings, "wb") as file:
            plistlib.dump({"publicKey": public, "masters": []}, file)
        cls.log = open(cls.folder + "/log", "w")
        cls.client = subprocess.Popen([CLIENT, "--test", str(PORT), settings], stderr=cls.log)
        time.sleep(4)

    @classmethod
    def tearDownClass(cls):
        cls.client.terminate()
        cls.client.wait()
        cls.log.close()
        cls.temporary.cleanup()

    def run_master(self, *commands, key=None, address="127.0.0.1:%d" % PORT):
        result = subprocess.run([MASTER, "--remote", address, key or self.key, "teacher"] + list(commands),
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=60)
        return result.returncode, result.stdout.decode()

    def client_log(self):
        with open(self.folder + "/log") as file:
            return file.read()

    def test_picture(self):
        path = self.folder + "/pixels"
        for _ in range(3):
            code, text = self.run_master("pixels", path)
            self.assertEqual(code, 0, text)
            self.assertIn("screen 330 x 200", text)
            with open(path, "rb") as file:
                data = file.read()
            rows = [[int.from_bytes(data[(y * 330 + x) * 4:(y * 330 + x) * 4 + 3], "little") for x in range(330)]
                    for y in range(200)]
            self.assertIn(rows, [test_app.expected_picture(step) for step in range(4)])

    def test_screen_size_changes(self):
        marker = self.folder + "/settings.plist.small"
        master = subprocess.Popen([MASTER, "--remote", "127.0.0.1:%d" % PORT, self.key, "teacher", "wait", "4",
                                   "pixels", self.folder + "/small", "state"], stdout=subprocess.PIPE)
        try:
            time.sleep(3)
            open(marker, "w").close()
            text = master.communicate(timeout=60)[0].decode()
        finally:
            os.remove(marker)
        self.assertEqual(master.returncode, 0, text)
        self.assertEqual(os.path.getsize(self.folder + "/small"), 220 * 120 * 4)

    def test_control(self):
        code, text = self.run_master("click", "33,44", "type", "aB", "key", "ff0d", "lock", "wait", "1", "state",
                                     "unlock", "wait", "1", "state", "message", "5 < 6 & more", "restart", "shutdown")
        self.assertEqual(code, 0, text)
        self.assertIn("locked 1", text)
        self.assertIn("locked 0", text)
        log = self.client_log()
        for line in ("MOUSE 1 33 44 0 1", "KEY 0 1 0 0", "KEY 11 1 20000 0", "KEY 36 1 0 0", "LOCK 1", "LOCK 0",
                     "MESSAGE Message from teacher|5 < 6 & more", "POWER R", "POWER S"):
            self.assertIn(line, log)

    def test_original_veyon(self):
        """Login, pictures and features as the original Veyon for Windows sent them."""
        data, facts = recording()
        player = Player(data)
        path = self.folder + "/original"
        code, text = self.run_master("wait", "4", "state", "pixels", path, address=player.address)
        self.assertEqual(code, 0, text)
        self.assertIn("screen %(width)d x %(height)d" % facts, text)
        self.assertIn("updates %d, locked 0, user %s" % (facts["updates"], facts["user"]), text)
        with open(path, "rb") as file:
            pixels = file.read()
        print("original Veyon: %d updates, encodings %s" % (facts["updates"], facts["encodings"]))
        self.assertEqual(hashlib.sha256(rgb(pixels)).hexdigest(), facts["sha256"])

        # was the answer to the login right?
        sent = Bytes(data)
        sent.recv(12)
        sent.recv(sent.recv(1)[0])
        vm.recv_message(sent, 1 << 20)
        vm.recv_message(sent, 1 << 20)
        with open(self.folder + "/challenge", "wb") as file:
            file.write(vm.recv_message(sent, 1 << 20).read())
        answer = Bytes(player.answers[0])
        self.assertEqual(answer.recv(13), b"RFB 003.008\n\x28")
        self.assertEqual(vm.recv_message(answer, 1 << 20).read(), 3)
        login = vm.recv_message(answer, 1 << 20)
        self.assertEqual(login.read(), "teacher")
        with open(self.folder + "/signature", "wb") as file:
            file.write(login.read())
        test_app.openssl("dgst", "-sha512", "-prverify", self.key, "-signature", self.folder + "/signature",
                         self.folder + "/challenge")

    def test_difficult_pictures(self):
        """Overlapping copies, a compressed stream in several parts, a new screen size."""
        data, facts = recording()
        width, height = facts["width"], facts["height"]
        stream = zlib.compressobj()
        picture = bytearray(b"".join(bytes((x & 255, y & 255, x * y >> 4 & 255, 0)) for y in range(height)
                                     for x in range(width)))

        def compressed(raw):
            part = stream.compress(bytes(raw)) + stream.flush(zlib.Z_SYNC_FLUSH)
            return struct.pack(">I", len(part)) + part

        def paste(x, y, w, h, raw):
            for row in range(h):
                at = ((y + row) * width + x) * 4
                picture[at:at + w * 4] = raw[row * w * 4:(row + 1) * w * 4]

        def cut(x, y, w, h):
            return b"".join(bytes(picture[((y + row) * width + x) * 4:((y + row) * width + x + w) * 4]) for row in range(h))

        def rectangle(x, y, w, h, encoding, content=b""):
            return struct.pack(">HHHHi", x, y, w, h, encoding) + content

        parts = [rectangle(0, 0, width, height, 6, compressed(picture))]
        for x, y, w, h, fx, fy in ((40, 60, 300, 200, 40, 50), (40, 50, 300, 200, 40, 60), (45, 70, 300, 200, 40, 70),
                                   (30, 90, 300, 200, 40, 90), (0, 0, 1, 1, width - 1, height - 1)):
            parts.append(rectangle(x, y, w, h, 1, struct.pack(">HH", fx, fy)))
            paste(x, y, w, h, cut(fx, fy, w, h))
        for number in range(6):
            raw = os.urandom(90 * 70 * 4) if number % 2 else bytes((number, 9, 200, 0)) * 90 * 70
            parts.append(rectangle(width - 90, number * 60, 90, 70, 6, compressed(raw)))
            paste(width - 90, number * 60, 90, 70, raw)
        raw = os.urandom(33 * 21 * 4)
        parts.append(rectangle(500, 300, 33, 21, 0, raw))
        paste(500, 300, 33, 21, raw)
        first = struct.pack(">BxH", 0, len(parts)) + b"".join(parts)
        path = self.folder + "/difficult"
        code, text = self.run_master("wait", "2", "pixels", path, address=Player(data[:facts["login"]] + first).address)
        self.assertEqual(code, 0, text)
        with open(path, "rb") as file:
            self.assertEqual(rgb(file.read()), rgb(picture))

        small = os.urandom(320 * 210 * 4)
        second = struct.pack(">BxH", 0, 2) + rectangle(0, 0, 320, 210, -223) + rectangle(0, 0, 320, 210, 6, compressed(small))
        code, text = self.run_master("wait", "2", "pixels", path,
                                     address=Player(data[:facts["login"]] + first + second).address)
        self.assertEqual(code, 0, text)
        with open(path, "rb") as file:
            self.assertEqual(rgb(file.read()), rgb(small))

        # a damaged picture must end the connection, not the app
        for bad in (rectangle(width - 5, 0, 90, 70, 0), rectangle(0, 0, 9, 9, 6, struct.pack(">I", 5) + b"wrong"),
                    rectangle(0, 0, 9, 9, 99)):
            code, text = self.run_master("wait", "2", address=Player(
                data[:facts["login"]] + first + struct.pack(">BxH", 0, 1) + bad).address)
            self.assertIn(code, (0, 1), text)
            self.assertNotIn("Exception", text)

    def test_window_with_original_veyon(self):
        address = Player(recording()[0]).address
        folder = tempfile.mkdtemp()
        subprocess.run([MASTER, "--protect", self.key, "secret", folder], check=True, stdout=subprocess.DEVNULL)
        with open(folder + "/computers.plist", "wb") as file:
            plistlib.dump([{"name": "PC-%02d" % number, "address": address} for number in range(1, 7)], file)
        text = self.run_window(folder, "secret", "control", "master-original")
        self.assertIn("6 of 6 connected", text)
        photo("master-original-main", folder + "/main.png")
        photo("master-original-control", folder + "/control.png")

    def test_problems_are_explained(self):
        code, text = self.run_master(key=self.other)
        self.assertEqual(code, 1)
        self.assertIn("did not accept the key", text)
        code, text = self.run_master(address="127.0.0.1:21299")
        self.assertEqual(code, 1)
        self.assertIn("Is the Veyon Service running?", text)
        code, text = self.run_master(address="no-such-pc.invalid")
        self.assertEqual(code, 1)
        self.assertIn("No computer with this name", text)

    def test_key_protection(self):
        for key, name in ((self.key, "teacher"), (self.folder + "/private", "teacher"), (self.other, "other")):
            folder = tempfile.mkdtemp()
            result = subprocess.run([MASTER, "--protect", key, "pässword", folder], stdout=subprocess.PIPE)
            self.assertEqual(result.stdout.decode().strip(), "key %s, protected" % name)
            with open(folder + "/key.plist", "rb") as file:
                self.assertNotIn(b"PRIVATE KEY", file.read())
        with open(self.folder + "/public.pem", "wb") as file:
            file.write(test_app.openssl("rsa", "-in", self.key, "-pubout"))
        result = subprocess.run([MASTER, "--protect", self.folder + "/public.pem", "x", "/tmp"], stdout=subprocess.PIPE)
        self.assertIn("PUBLIC key", result.stdout.decode())

    def test_window(self):
        folder = tempfile.mkdtemp()
        subprocess.run([MASTER, "--protect", self.key, "secret", folder], check=True, stdout=subprocess.DEVNULL)
        with open(folder + "/computers.plist", "wb") as file:
            plistlib.dump([{"name": "PC-01", "address": "127.0.0.1:%d" % PORT},
                           {"name": "PC-02", "address": "127.0.0.1:%d" % PORT},
                           {"name": "PC-03", "address": "127.0.0.1:21299"},
                           {"name": "PC-04", "address": "no-such-pc.invalid"}], file)
        text = self.run_window(folder, "secret", "control", "master-overview")
        self.assertIn('window main: "Veyon Master for Mac (unofficial)", visible 1', text)
        self.assertIn("2 of 4 connected", text)
        self.assertIn('window control: "Control: PC-01', text)
        photo("master-window-main", folder + "/main.png")
        photo("master-window-control", folder + "/control.png")

        folder = tempfile.mkdtemp()
        text = self.run_window(folder, "", "main", "master-welcome")
        self.assertIn("visible 1", text)
        photo("master-window-welcome", folder + "/main.png")

    def run_window(self, folder, password, last, name):
        """Open the app and wait until it has drawn its last window into a file."""
        with open(folder + "/output", "w") as output:
            app = subprocess.Popen([MASTER, "--test", folder, password], stdout=output)
        try:
            for _ in range(80):
                time.sleep(0.5)
                self.assertIsNone(app.poll(), "the app has crashed")
                if os.path.exists(folder + "/%s.png" % last):
                    break
            time.sleep(1)
            photo(name)
        finally:
            app.terminate()
            app.wait()
        with open(folder + "/output") as output:
            text = output.read()
        print(text)
        return text


def photo(name, path=None):
    """Print a photo of the screen or this picture file."""
    if not path:
        path = "build/%s.png" % name
        subprocess.run(["sudo", "-n", "killall", "UserNotificationCenter"], stderr=subprocess.DEVNULL)
        time.sleep(1)
        subprocess.run(["screencapture", "-x", path], check=True)
    subprocess.run(["sips", "-Z", "1100", "-s", "format", "jpeg", "-s", "formatOptions", "50", path,
                    "--out", "build/%s.jpg" % name], check=True, stdout=subprocess.DEVNULL)
    with open("build/%s.jpg" % name, "rb") as file:
        print("PHOTO %s %s" % (name, base64.b64encode(file.read()).decode()))


if __name__ == "__main__":
    MASTER = sys.argv.pop(2)
    CLIENT = sys.argv.pop(1)
    unittest.main(verbosity=2)
