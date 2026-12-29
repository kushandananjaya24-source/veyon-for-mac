# SPDX-License-Identifier: GPL-2.0-or-later
#
# Tests the Master app with the client app in its test mode. Runs on macOS:
#   python3 tests/test_master.py <client executable> <master executable>
#
# .github/workflows/real-veyon.yml tests it with the original Veyon.

import base64
import os
import plistlib
import subprocess
import sys
import tempfile
import time
import unittest

import test_app

CLIENT = MASTER = None
PORT = 21200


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
