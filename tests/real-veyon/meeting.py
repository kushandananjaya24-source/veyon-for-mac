# SPDX-License-Identifier: GPL-2.0-or-later
#
# Lets a test Windows computer and a test Mac of two different services meet.
# Runs on Windows: the Mac leaves its public key here. Both computers and the key
# exist only for one test.
#   python meeting.py                       serves until it is stopped
#   python meeting.py --wait <port> <text>  waits until this port sends the text
import http.server
import os
import socket
import sys
import time

FILES = {"/ready": "build/ready", "/note": "build/note.txt"}


class Meeting(http.server.BaseHTTPRequestHandler):
    def answer(self, code, data=b""):
        self.send_response(code)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/hello":
            self.answer(200, b"hello")
        elif self.path in FILES and os.path.exists(FILES[self.path]):
            with open(FILES[self.path], "rb") as file:
                self.answer(200, file.read())
        else:
            self.answer(404)

    def do_POST(self):
        data = self.rfile.read(min(int(self.headers.get("Content-Length", 0)), 4000))
        if self.path == "/public.pem" and data.startswith(b"-----BEGIN PUBLIC KEY-----") and \
                not os.path.exists("key/public.pem"):
            os.makedirs("key", exist_ok=True)
            with open("key/new.pem", "wb") as file:
                file.write(data)
            os.rename("key/new.pem", "key/public.pem")
            self.answer(200)
        elif self.path == "/done":
            open("build/done", "w").close()
            self.answer(200)
        else:
            self.answer(400)

    def log_message(self, *arguments):
        pass


if sys.argv[1:2] == ["--wait"]:
    end = time.time() + 20 * 60
    while time.time() < end:
        try:
            with socket.create_connection(("127.0.0.1", int(sys.argv[2])), timeout=15) as sock:
                if sys.argv[3].encode() in sock.recv(1000):
                    print("port %s works" % sys.argv[2])
                    sys.exit(0)
        except OSError:
            pass
        time.sleep(5)
    print("port %s does not work" % sys.argv[2])
    sys.exit(1)
http.server.ThreadingHTTPServer(("127.0.0.1", 12300), Meeting).serve_forever()