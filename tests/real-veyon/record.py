# SPDX-License-Identifier: GPL-2.0-or-later
#
# Records on a Windows test computer what the original Veyon sends, so that
# tests/test_master.py can play it to the Master app on any Mac.
#   python tests/real-veyon/record.py key/private.pem
# Writes recording.bin (all bytes from Veyon) and recording.json (what the Master
# app has to make of them) next to this file.
import hashlib
import json
import os
import subprocess
import sys

import check_protocol as cp
import veyon_messages as vm


class Recorder:
    def __init__(self, sock):
        self.sock, self.data = sock, bytearray()

    def recv(self, count):
        data = self.sock.recv(count)
        self.data += data
        return data

    def __getattr__(self, name):
        return getattr(self.sock, name)


cp.wrap = Recorder
master = cp.Master(sys.argv[1])
login = len(master.sock.data)
master.send(vm.USER_INFO)
master.send(vm.ACTIVE_FEATURES)
master.run(4)
notepad = subprocess.Popen(["notepad.exe"])
master.run(4)
for letter in "Hello from the original Veyon":
    master.key(ord(letter))
master.run(3)
master.send(vm.SCREEN_LOCK, 0)
master.run(4)
locked = str(vm.SCREEN_LOCK) in str(master.last(vm.ACTIVE_FEATURES))
master.send(vm.SCREEN_LOCK, 1)
master.run(5)
notepad.kill()

folder = os.path.dirname(os.path.abspath(__file__))
user = master.last(vm.USER_INFO)
facts = {
    "width": master.width, "height": master.height, "login": login, "updates": master.updates,
    "user": user.get("1") or user.get("0"), "encodings": {str(k): v for k, v in master.encodings_seen.items()},
    "sha256": hashlib.sha256(master.image.tobytes()).hexdigest(),
}
with open(folder + "/recording.bin", "wb") as file:
    file.write(master.sock.data)
with open(folder + "/recording.json", "w", newline="\n") as file:
    json.dump(facts, file, indent=1)
print("%d KB, was locked: %s, %s" % (len(master.sock.data) // 1024, locked, facts))
cp.photo("recorded", master.image)
sys.exit(0 if locked and facts["user"] else 1)