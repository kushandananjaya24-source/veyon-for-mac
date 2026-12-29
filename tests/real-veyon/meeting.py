# SPDX-License-Identifier: GPL-2.0-or-later
#
# Lets a test Mac and a test Windows computer of two different services find each
# other. Windows gets the public key here and leaves its address.
import http.server
import os
import re


class Meeting(http.server.BaseHTTPRequestHandler):
    def answer(self, code, data=b""):
        self.send_response(code)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        path = {"/public.pem": "key/public.pem", "/done": "build/done"}.get(self.path)
        if path and os.path.exists(path):
            with open(path, "rb") as file:
                self.answer(200, file.read())
        else:
            self.answer(404)

    def do_POST(self):
        text = self.rfile.read(min(int(self.headers.get("Content-Length", 0)), 1000)).decode("utf-8", "replace").strip()
        if self.path == "/address" and re.fullmatch(r"[a-z0-9-]+\.trycloudflare\.com", text):
            os.makedirs("build/windows", exist_ok=True)
            with open("build/windows/address.txt", "w") as file:
                file.write(text)
            self.answer(200)
        elif self.path == "/note":
            print("NOTE FROM WINDOWS: %r" % text, flush=True)
            self.answer(200)
        else:
            self.answer(400)

    def log_message(self, *arguments):
        pass


http.server.ThreadingHTTPServer(("127.0.0.1", 12300), Meeting).serve_forever()
