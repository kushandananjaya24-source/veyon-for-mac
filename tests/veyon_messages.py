# SPDX-License-Identifier: GPL-2.0-or-later
#
# Veyon's messages in Python, for the tests. Written independently of src/, so
# that a mistake there does not cancel itself out.
#
# The format follows the Veyon source code, Copyright (c) Tobias Junghans and
# the Veyon contributors, https://github.com/veyon/veyon

import struct
import uuid


class ProtocolError(Exception):
    """The peer sent something invalid, or closed the connection."""


# ---- Qt data format (QDataStream, version Qt_5_5), see core/src/VariantStream.cpp

T_BOOL, T_INT, T_LONGLONG, T_MAP, T_LIST = 1, 2, 4, 8, 9
T_STRING, T_STRINGLIST, T_BYTES, T_RECT, T_UUID = 10, 11, 12, 19, 30

MAX_DEPTH = 3
MAX_ITEMS = 1024
NULL_LENGTH = 0xFFFFFFFF


class StringList(list):
    """A list of str that is sent as QStringList rather than QVariantList."""


class Rect(tuple):
    """(x, y, width, height)"""


def _pack_string(text):
    data = text.encode("utf-16-be", "replace")
    return struct.pack(">I", len(data)) + data


def pack_variant(value):
    if isinstance(value, bool):
        kind, data = T_BOOL, struct.pack(">?", value)
    elif isinstance(value, int):
        kind, data = T_INT, struct.pack(">i", value)
    elif isinstance(value, str):
        kind, data = T_STRING, _pack_string(value)
    elif isinstance(value, (bytes, bytearray)):
        kind, data = T_BYTES, struct.pack(">I", len(value)) + bytes(value)
    elif isinstance(value, uuid.UUID):
        kind, data = T_UUID, value.bytes
    elif isinstance(value, Rect):
        x, y, w, h = value
        # QRect is stored as left, top, right, bottom with inclusive edges
        kind, data = T_RECT, struct.pack(">iiii", x, y, x + w - 1, y + h - 1)
    elif isinstance(value, StringList):
        kind = T_STRINGLIST
        data = struct.pack(">I", len(value)) + b"".join(_pack_string(s) for s in value)
    elif isinstance(value, list):
        kind = T_LIST
        data = struct.pack(">I", len(value)) + b"".join(pack_variant(v) for v in value)
    elif isinstance(value, dict):
        kind = T_MAP
        data = struct.pack(">I", len(value)) + b"".join(
            _pack_string(k) + pack_variant(v) for k, v in value.items())
    else:
        raise TypeError("cannot send %r" % type(value))
    return struct.pack(">IB", kind, 0) + data


class VariantReader:
    def __init__(self, data):
        self.data = data
        self.pos = 0

    def _take(self, count):
        end = self.pos + count
        if end > len(self.data):
            raise ProtocolError("message too short")
        chunk = self.data[self.pos:end]
        self.pos = end
        return chunk

    def _u32(self):
        return struct.unpack(">I", self._take(4))[0]

    def _string(self):
        length = self._u32()
        if length == NULL_LENGTH:
            return ""
        return self._take(length).decode("utf-16-be", "replace")

    def _count(self):
        count = self._u32()
        if count > MAX_ITEMS:
            raise ProtocolError("too many items")
        return count

    def read(self, depth=0):
        if depth > MAX_DEPTH:
            raise ProtocolError("data nested too deeply")
        kind = self._u32()
        self._take(1)  # "is null" flag
        if kind == T_BOOL:
            return self._take(1) != b"\0"
        if kind == T_INT:
            return struct.unpack(">i", self._take(4))[0]
        if kind == T_LONGLONG:
            return struct.unpack(">q", self._take(8))[0]
        if kind == T_STRING:
            return self._string()
        if kind == T_BYTES:
            length = self._u32()
            return b"" if length == NULL_LENGTH else self._take(length)
        if kind == T_UUID:
            return uuid.UUID(bytes=self._take(16))
        if kind == T_RECT:
            left, top, right, bottom = struct.unpack(">iiii", self._take(16))
            return Rect((left, top, right - left + 1, bottom - top + 1))
        if kind == T_STRINGLIST:
            return StringList([self._string() for _ in range(self._count())])
        if kind == T_LIST:
            return [self.read(depth + 1) for _ in range(self._count())]
        if kind == T_MAP:
            result = {}
            for _ in range(self._count()):
                key = self._string()
                result[key] = self.read(depth + 1)
            return result
        raise ProtocolError("unknown data type %d" % kind)


def pack_message(*values):
    body = b"".join(pack_variant(v) for v in values)
    return struct.pack(">I", len(body)) + body


# ---- Sockets

def recv_exact(sock, count):
    data = bytearray()
    while len(data) < count:
        chunk = sock.recv(min(count - len(data), 65536))
        if not chunk:
            raise ProtocolError("connection closed")
        data += chunk
    return bytes(data)


def recv_message(sock, limit):
    size = struct.unpack(">I", recv_exact(sock, 4))[0]
    if size > limit:
        raise ProtocolError("message too large")
    return VariantReader(recv_exact(sock, size))


# ---- Features

MONITORING = uuid.UUID("edad8259-b4ef-4ca5-90e6-f238d0fda694")
APP_VERSION = uuid.UUID("58f5d5d5-9929-48f4-a995-f221c150ae26")
ACTIVE_FEATURES = uuid.UUID("a0a96fba-425d-414a-aaf4-352b76d7c4f3")
USER_INFO = uuid.UUID("79a5e74d-50bd-4aab-8012-0e70dc08cc72")
SESSION_INFO = uuid.UUID("699ed9dd-f58b-477b-a0af-df8105571b3c")
SCREENS = uuid.UUID("d5bbc486-7bc5-4c36-a9a8-1566c8b0091a")
SCREEN_LOCK = uuid.UUID("ccb535a2-1d24-4cc1-a709-8b47d2b2ac79")
INPUT_LOCK = uuid.UUID("e4a77879-e544-4fec-bc18-e534f33b934c")
TEXT_MESSAGE = uuid.UUID("e75ae9c8-ac17-4d00-8f0d-019348346208")
REBOOT = uuid.UUID("4f7d98f0-395a-4fff-b968-e49b8d0f748c")
POWER_DOWN = uuid.UUID("6f5a27a0-0e2f-496e-afcc-7aae62eede10")
POWER_DOWN_NOW = uuid.UUID("a88039f2-6716-40d8-b4e1-9f5cd48e91ed")
POWER_DOWN_UPDATES = uuid.UUID("09bcb3a1-fc11-4d03-8cf1-efd26be8655b")
POWER_DOWN_CONFIRMED = uuid.UUID("ea2406be-d5c7-42b8-9f04-53469d3cc34c")
POWER_DOWN_DELAYED = uuid.UUID("352de795-7fc4-4850-bc57-525bcb7033f5")
