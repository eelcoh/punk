"""The web server of test/browser.sh: serves a folder, and the endpoints
the HTTP fixture (test/browser/http) calls under /api/.

    python3 server.py PORT FOLDER

Every request to /api/ is noted, and /api/log answers with the paths seen
so far, so a test can check that a refused request never arrived. Answers
allow any origin (CORS), so the same endpoints serve the page's own origin
and a second one.
"""

import http.server
import json
import sys
import threading
import time

seen = []
lock = threading.Lock()


class Handler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def end_headers(self):
        if self.path.startswith("/api/"):
            self.send_header("Access-Control-Allow-Origin", "*")
            self.send_header("Access-Control-Allow-Headers", "x-test, authorization, content-type")
            self.send_header("Access-Control-Allow-Methods", "GET, POST, PUT, DELETE")
            self.send_header("Cache-Control", "no-store")
        super().end_headers()

    def answer(self, status, body, mime="text/plain; charset=utf-8", headers=()):
        data = body if isinstance(body, bytes) else body.encode()
        self.send_response(status)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(data)))
        for name, value in headers:
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(data)

    def api(self):
        path = self.path.split("?")[0]
        if path != "/api/log":
            with lock:
                seen.append(self.path)
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length).decode() if length else ""
        if path == "/api/items":
            self.answer(200, json.dumps([{"name": "a", "count": 1}, {"name": "b", "count": 2}]), "application/json")
        elif path == "/api/text":
            self.answer(200, "hello")
        elif path == "/api/echo":
            h = self.headers
            self.answer(200, f"{self.command} {h.get('Content-Type')} {h.get('X-Test')} {h.get('Authorization')} {h.get('Cookie')} {h.get('Referer')} {body}")
        elif path == "/api/slow":
            time.sleep(2)
            self.answer(200, "late")
        elif path == "/api/fail":
            self.answer(500, "broken")
        elif path == "/api/busy":
            expose = [("Access-Control-Expose-Headers", "Retry-After")] if "exposed" in self.path else []
            self.answer(429, "busy", headers=[("Retry-After", "120"), *expose])
        elif path == "/api/full":
            self.answer(429, b"x" * (16 * 1024 * 1024), headers=[("X-Long", "y" * 60000)])
        elif path == "/api/bad":
            self.answer(200, '[{"oops": 1}]', "application/json")
        elif path == "/api/redirect":
            self.answer(302, "", headers=[("Location", "/api/text")])
        elif path == "/api/big":
            self.answer(200, b"x" * (16 * 1024 * 1024 + 1))
        elif path == "/api/log":
            with lock:
                self.answer(200, json.dumps(seen), "application/json")
        else:
            self.answer(404, "no such endpoint")

    def do_GET(self):
        if self.path.startswith("/api/"):
            self.api()
        else:
            super().do_GET()

    def do_POST(self):
        self.api()

    def do_PUT(self):
        self.api()

    def do_OPTIONS(self):
        self.send_response(204)
        self.end_headers()


def main():
    port = int(sys.argv[1])
    folder = sys.argv[2]
    handler = lambda *a, **k: Handler(*a, directory=folder, **k)
    server = http.server.ThreadingHTTPServer(("127.0.0.1", port), handler)
    server.serve_forever()


if __name__ == "__main__":
    main()
