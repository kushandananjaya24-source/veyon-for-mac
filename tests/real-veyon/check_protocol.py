# SPDX-License-Identifier: GPL-2.0-or-later
#
# Checks on a Windows test computer that the original Veyon answers as this
# project expects. Does the same steps as master/Remote.m, in the same order:
#   python tests/real-veyon/check_protocol.py key/private.pem key/other.pem
# Needs no Mac. Prints pictures as "PHOTO <name> <base64>".

import base64
import io
import os
import socket
import struct
import subprocess
import sys
import time
import zlib

from PIL import Image, ImageGrab

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import veyon_messages as vm  # noqa: E402


class Refused(Exception):
    pass


def wrap(sock):
    return sock  # record.py puts its recorder here


class Master:
    def __init__(self, key, name="teacher", encodings=(16, 6, 1, 0, -223)):
        self.sock = wrap(socket.create_connection(("127.0.0.1", 11100), timeout=30))
        self.inflate, self.inflate_zlib = zlib.decompressobj(), zlib.decompressobj()
        self.messages, self.encodings_seen, self.bytes = [], {}, 0
        self.updates = 0
        recv = lambda count: vm.recv_exact(self.sock, count)  # noqa: E731
        self.version = recv(12)
        self.sock.sendall(b"RFB 003.008\n")
        self.security = list(recv(recv(1)[0]))
        self.sock.sendall(bytes([40]))
        message = vm.recv_message(self.sock, 1 << 20)
        self.types = [message.read() for _ in range(message.read())]
        self.sock.sendall(vm.pack_message(3, "teacher"))
        self.acknowledged = vm.recv_message(self.sock, 1 << 20).data
        challenge = vm.recv_message(self.sock, 1 << 20).read()
        self.challenge_length = len(challenge)
        signature = subprocess.run(["openssl", "dgst", "-sha512", "-sign", key], input=challenge,
                                   stdout=subprocess.PIPE, check=True).stdout
        self.sock.sendall(vm.pack_message(name, signature))
        try:
            result = struct.unpack(">I", recv(4))[0]
        except (vm.ProtocolError, OSError) as error:
            raise Refused("closed: %s" % error)
        if result:
            raise Refused("result %d" % result)
        self.sock.sendall(b"\1")
        head = recv(24)
        self.width, self.height = struct.unpack(">HH", head[:4])
        self.format = head[4:17]
        self.name = recv(struct.unpack(">I", head[20:])[0])
        if not self.width:
            raise Refused("access rules")
        self.image = Image.new("RGB", (self.width, self.height))
        self.sock.sendall(bytes([0, 0, 0, 0, 32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0]))
        self.sock.sendall(struct.pack(">BxH%di" % len(encodings), 2, len(encodings), *encodings))
        self.request(0)

    def request(self, incremental):
        self.sock.sendall(struct.pack(">BBHHHH", 3, incremental, 0, 0, self.width, self.height))

    def send(self, feature, command=0, arguments=None):
        self.sock.sendall(bytes([41]) + vm.pack_message(feature, command, arguments or {}))

    def pointer(self, buttons, x, y):
        self.sock.sendall(struct.pack(">BBHH", 5, buttons, x, y))

    def key(self, symbol):
        for down in (1, 0):
            self.sock.sendall(struct.pack(">BBxxI", 4, down, symbol))
        time.sleep(0.05)

    def run(self, seconds):
        """Handles messages for some time, and asks for new pictures as the app does."""
        end = time.time() + seconds
        while time.time() < end:
            self.sock.settimeout(max(0.05, end - time.time()))
            try:
                kind = self.sock.recv(1)
            except socket.timeout:
                break
            finally:
                self.sock.settimeout(30)
            if not kind:
                raise vm.ProtocolError("connection closed")
            self.handle(kind[0])

    def handle(self, kind):
        recv = lambda count: vm.recv_exact(self.sock, count)  # noqa: E731
        if kind == 41:
            message = vm.recv_message(self.sock, 1 << 24)
            self.messages.append((message.read(), message.read(), message.read()))
        elif kind == 0:
            self.updates += 1
            for _ in range(struct.unpack(">xH", recv(3))[0]):
                x, y, w, h, encoding = struct.unpack(">HHHHi", recv(12))
                self.encodings_seen[encoding] = self.encodings_seen.get(encoding, 0) + 1
                if encoding == -223:
                    self.width, self.height = w, h
                    self.image = Image.new("RGB", (w, h))
                elif encoding == 0:
                    self.bytes += w * h * 4
                    self.image.paste(Image.frombytes("RGB", (w, h), recv(w * h * 4), "raw", "BGRX"), (x, y))
                elif encoding == 1:
                    fx, fy = struct.unpack(">HH", recv(4))
                    self.image.paste(self.image.crop((fx, fy, fx + w, fy + h)), (x, y))
                elif encoding == 16:
                    size = struct.unpack(">I", recv(4))[0]
                    self.bytes += size
                    data = self.inflate.decompress(recv(size))
                    self.zrle(x, y, w, h, data)
                elif encoding == 6:  # zlib: raw pixels, compressed as one stream
                    size = struct.unpack(">I", recv(4))[0]
                    self.bytes += size
                    data = self.inflate_zlib.decompress(recv(size))
                    self.image.paste(Image.frombytes("RGB", (w, h), data, "raw", "BGRX"), (x, y))
                elif encoding == 9:  # ultra: LZO, only counted here
                    size = struct.unpack(">I", recv(4))[0]
                    self.bytes += size
                    recv(size)
                else:
                    raise vm.ProtocolError("encoding %d" % encoding)
            time.sleep(0.05)
            self.request(1)
        elif kind == 3:
            recv(struct.unpack(">xxxI", recv(7))[0])
        elif kind == 1:
            recv(struct.unpack(">xxxH", recv(5))[0] * 6)
        elif kind != 2:
            raise vm.ProtocolError("message %d" % kind)

    def zrle(self, x, y, w, h, data):
        at = 0
        for ty in range(y, y + h, 64):
            for tx in range(x, x + w, 64):
                tw, th = min(64, x + w - tx), min(64, y + h - ty)
                kind, at = data[at], at + 1
                pixels = bytearray()
                if kind == 0:
                    pixels, at = data[at:at + tw * th * 3], at + tw * th * 3
                elif kind == 1:
                    pixels, at = data[at:at + 3] * (tw * th), at + 3
                elif kind <= 16 or kind >= 130:
                    count = kind & 127
                    palette = [data[at + i * 3:at + i * 3 + 3] for i in range(count)]
                    at += count * 3
                    if kind <= 16:
                        bits = 1 if count == 2 else 2 if count <= 4 else 4
                        for _ in range(th):
                            row = data[at:at + (tw * bits + 7) // 8]
                            at += len(row)
                            for i in range(tw):
                                pixels += palette[row[i * bits // 8] >> (8 - bits - i * bits % 8) & ((1 << bits) - 1)]
                    else:
                        while len(pixels) < tw * th * 3:
                            index, at = data[at], at + 1
                            length = 1
                            if index & 128:
                                while True:
                                    length, at = length + data[at], at + 1
                                    if data[at - 1] != 255:
                                        break
                            pixels += palette[index & 127] * length
                elif kind == 128:
                    while len(pixels) < tw * th * 3:
                        colour, at = data[at:at + 3], at + 3
                        length = 1
                        while True:
                            length, at = length + data[at], at + 1
                            if data[at - 1] != 255:
                                break
                        pixels += colour * length
                else:
                    raise vm.ProtocolError("tile %d" % kind)
                self.image.paste(Image.frombytes("RGB", (tw, th), bytes(pixels), "raw", "BGR"), (tx, ty))
        assert at == len(data), (at, len(data))

    def last(self, feature):
        for entry in reversed(self.messages):
            if entry[0] == feature:
                return entry[2]
        return None


def photo(name, image):
    image = image.convert("RGB")
    image.thumbnail((900, 900))
    out = io.BytesIO()
    image.save(out, "JPEG", quality=50)
    print("PHOTO %s %s" % (name, base64.b64encode(out.getvalue()).decode()))


problems = []


def check(name, good, detail=""):
    print("%s  %s  %s" % ("ok     " if good else "PROBLEM", name, detail))
    if not good:
        problems.append(name)


def refused(key, name):
    try:
        Master(key, name)
        return "accepted"
    except Refused as error:
        return str(error)
    except (vm.ProtocolError, OSError) as error:
        return "closed: %s" % error


def measure(key):
    """Which list of encodings makes Veyon compress the picture?"""
    for name, encodings in (
            ("without zlib", (16, 1, 0, -223)),
            ("zlib", (6, 1, 0, -223)),
            ("zlib, level 1", (6, 1, 0, -255, -223)),
            ("zlib, level 6", (6, 1, 0, -250, -223)),
            ("as the app", (16, 6, 1, 0, -223)),
            ("hextile", (5, 1, 0, -223)),
            ("tight", (7, 1, 0, -223)),
            ("ultra", (9, 1, 0, -223)),
            ("like Veyon Master", (16, 9, 1, 5, 6, 4, 2, 0, -247, -23, -224, -223))):
        try:
            master = Master(key, encodings=encodings)
            master.run(4)
            print("%-26s %6d KB in 4 s, %s" % (name, master.bytes // 1024, master.encodings_seen))
            real, seen = ImageGrab.grab().convert("RGB").resize((160, 100)), master.image.resize((160, 100))
            same = sum(abs(p - q) < 24 for p, q in zip(real.tobytes(), seen.tobytes())) * 100 // (160 * 100 * 3)
            print("%-26s picture %d %% right" % ("", same))
            master.sock.close()
        except (vm.ProtocolError, OSError, AssertionError) as error:
            print("%-26s %s" % (name, error))
        time.sleep(1)


def main():
    key, other = sys.argv[1:3]
    measure(key)
    master = Master(key)
    check("login", True, "version %r, security %r, types %r, acknowledged %r" % (
        master.version, master.security, master.types, master.acknowledged))
    check("key file offered", 3 in master.types)
    check("challenge", master.challenge_length == 128, master.challenge_length)
    print("screen %d x %d, format %r, name %r" % (master.width, master.height, list(master.format), master.name))
    master.send(vm.USER_INFO)
    master.send(vm.ACTIVE_FEATURES)
    master.run(6)
    print("encodings:", master.encodings_seen)
    check("user", master.last(vm.USER_INFO) is not None, master.last(vm.USER_INFO))
    check("active features", master.last(vm.ACTIVE_FEATURES) is not None, master.last(vm.ACTIVE_FEATURES))

    real = ImageGrab.grab().convert("RGB")
    same = 0
    if real.size == master.image.size:
        a, b = real.resize((160, 100)).tobytes(), master.image.resize((160, 100)).tobytes()
        same = 100 * sum(abs(p - q) < 24 for p, q in zip(a, b)) // len(a)
    check("picture is right", same > 95, "%d %% like the real screen" % same)
    photo("picture", master.image)

    notepad = subprocess.Popen(["notepad.exe"])
    master.run(5)
    for letter in "Hello from the Mac protocol! 123 @ (ok)":
        master.key(ord(letter))
    master.key(0xFF0D)
    master.run(3)
    photo("typed", master.image)

    master.send(vm.TEXT_MESSAGE, 0, {"0": "5 &lt; 6 &amp; more<br>second line", "1": 1, "2": ""})
    master.run(4)
    photo("message", master.image)
    notepad.kill()

    master.send(vm.SCREEN_LOCK, 0)
    master.run(6)
    features = str(master.last(vm.ACTIVE_FEATURES))
    check("lock is reported", str(vm.SCREEN_LOCK) in features, features)
    photo("locked-seen-by-master", master.image)
    photo("locked-real-screen", ImageGrab.grab())
    master.send(vm.SCREEN_LOCK, 1)
    master.run(6)
    features = str(master.last(vm.ACTIVE_FEATURES))
    check("unlock is reported", str(vm.SCREEN_LOCK) not in features, features)
    photo("unlocked", master.image)

    before = len(master.messages)
    master.send(vm.MONITORING)
    master.run(3)
    check("sign of life", True, [str(m[0])[:8] for m in master.messages[before:]])
    master.sock.close()

    for name, arguments in (("wrong key", (other, "teacher")), ("unknown key name", (key, "nobody"))):
        started = time.time()
        answer = refused(*arguments)
        check(name + " is refused", answer != "accepted", "%s after %.1f s" % (answer, time.time() - started))
    again = Master(key)
    check("right key still works afterwards", again.width > 0)
    print("problems:", problems or "none")
    sys.exit(1 if problems else 0)


if __name__ == "__main__":
    main()
