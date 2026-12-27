#!/usr/bin/env python3
"""Probe generated hosts against real databases through an isolated outage relay.

Run after zig build; uses PUNK_TEST_POSTGRES (superuser) and PUNK_TEST_MONGO.
No database service is stopped. Each run owns its database, role, ports and apps.
"""
import contextlib
import http.client
import json
import os
from pathlib import Path
import selectors
import socket
import subprocess
import tempfile
import threading
import time
import urllib.parse
import uuid

ROOT = Path(__file__).resolve().parents[1]
PUNK = Path(os.environ.get("PUNK", ROOT / "zig-out/bin/punk")).resolve()


def wait_for(check, seconds=30):
    until = time.monotonic() + seconds
    while time.monotonic() < until:
        if check():
            return
        time.sleep(0.05)
    raise AssertionError("timed out waiting for health response")


def port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


class Relay:
    def __init__(self, target):
        self.target = target
        self.enabled = True
        self.lock = threading.Lock()
        self.connections = set()
        self.listener = socket.socket()
        self.listener.bind(("127.0.0.1", 0))
        self.port = self.listener.getsockname()[1]
        self.listener.listen()
        self.thread = threading.Thread(target=self.accept, daemon=True)
        self.thread.start()

    def accept(self):
        while True:
            try:
                incoming, _ = self.listener.accept()
            except OSError:
                return
            threading.Thread(target=self.forward, args=(incoming,), daemon=True).start()

    def forward(self, incoming):
        outgoing = None
        try:
            with self.lock:
                if not self.enabled:
                    return
                outgoing = socket.create_connection(self.target, timeout=1)
                self.connections.update((incoming, outgoing))
            with selectors.DefaultSelector() as selector:
                for sock, other in [(incoming, outgoing), (outgoing, incoming)]:
                    sock.setblocking(False)
                    selector.register(sock, selectors.EVENT_READ, other)
                while True:
                    for key, _ in selector.select(timeout=1):
                        data = key.fileobj.recv(65536)
                        if not data:
                            return
                        # Small database messages; let sendall wait for backpressure.
                        key.data.setblocking(True)
                        key.data.sendall(data)
                        key.data.setblocking(False)
        except (OSError, ValueError):
            pass
        finally:
            with self.lock:
                self.connections.discard(incoming)
                self.connections.discard(outgoing)
            incoming.close()
            if outgoing is not None:
                outgoing.close()

    def switch(self, enabled):
        with self.lock:
            self.enabled = enabled
            if not enabled:
                for sock in self.connections:
                    with contextlib.suppress(OSError):
                        sock.shutdown(socket.SHUT_RDWR)
                    sock.close()
                self.connections.clear()

    def close(self):
        self.switch(False)
        self.listener.close()


def url_at(url, relay_port, database=None, role=None, password=None, mongo=False):
    u = urllib.parse.urlsplit(url)
    user = role if role is not None else urllib.parse.unquote(u.username or "")
    secret = password if password is not None else urllib.parse.unquote(u.password or "")
    auth = ""
    if user:
        auth = urllib.parse.quote(user, safe="")
        if secret:
            auth += ":" + urllib.parse.quote(secret, safe="")
        auth += "@"
    query = dict(urllib.parse.parse_qsl(u.query))
    if mongo:
        query["directConnection"] = "true"
        query["tls"] = "false"
    return urllib.parse.urlunsplit((u.scheme, f"{auth}127.0.0.1:{relay_port}",
                                   "/" + database if database else u.path,
                                   urllib.parse.urlencode(query), ""))


def probe(listener_port, path, expected):
    conn = http.client.HTTPConnection("127.0.0.1", listener_port, timeout=2)
    try:
        conn.request("GET", path)
        response = conn.getresponse()
        body = response.read()
        assert body == b"", (path, response.status, body)
        return response.status == expected
    except (OSError, http.client.HTTPException):
        return False
    finally:
        conn.close()


@contextlib.contextmanager
def running(command, env, cwd, log):
    with subprocess.Popen(command, env=env, cwd=cwd, stdout=log, stderr=subprocess.STDOUT) as process:
        try:
            yield process
        finally:
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


def exercise(app, env, relay, release_startup):
    listener_port = port()
    env = dict(os.environ, **env, HOST="127.0.0.1", PORT=str(listener_port))
    live, ready = ("/health/live", "/health/ready") if "mongo" in app.name else ("/livez", "/readyz")
    with tempfile.TemporaryFile(mode="w+") as log:
        try:
            with running([str(app / "build" / app.name)], env, app, log) as server:
                wait_for(lambda: probe(listener_port, live, 200))
                assert server.poll() is None
                assert probe(listener_port, ready, 503)
                assert probe(listener_port, "/any-app-path", 503)
                release_startup()
                wait_for(lambda: probe(listener_port, ready, 200))
                relay.switch(False)
                wait_for(lambda: probe(listener_port, ready, 503))
                assert probe(listener_port, live, 200)
                relay.switch(True)
                wait_for(lambda: probe(listener_port, ready, 200))
                assert server.poll() is None
        except BaseException:
            log.seek(0)
            print(log.read())
            raise
    print(f"ok   {app.name}: startup, empty probes, database outage and recovery")


def route_collisions(work):
    subprocess.run([str(PUNK), "new", "server", "health-routes"], cwd=work, check=True)
    app = work / "health-routes"
    main = app / "src/Main.punk"
    source = main.read_text().replace("import Platform.Http", "import Routes\nimport Platform.Http", 1)
    source = source.replace("    withLog! respond! req", "    if Routes.reserved req then\n        Http.noContent\n\n    else\n        withLog! respond! req", 1)
    main.write_text(source)
    routes = app / "src/Routes.punk"
    for body in ['case H.segments req of\n        ["readyz"] -> True\n        _ -> False', 'req.path == "/readyz"']:
        routes.write_text("module Routes exposing (reserved)\n\nimport Platform.Http as H exposing [Request]\n\nreserved : Request -> Bool\nreserved req =\n    " + body + "\n")
        result = subprocess.run([str(PUNK), "check", "--json", "src/Main.punk"], cwd=app, text=True, capture_output=True)
        assert result.returncode != 0, result.stdout
        problems = json.loads(result.stdout)["problems"]
        assert any(p["code"] == "P507" and "Routes.punk" in p.get("file", "") for p in problems), problems
    with (app / "punk.toml").open("a") as f:
        f.write('\n[server]\nreadiness = "/health/ready"\n')
    subprocess.run([str(PUNK), "check", "--json", "src/Main.punk"], cwd=app, check=True)
    print("ok   P507: imported literal routes, field comparisons and configured paths")


def failed_startup(app, setting):
    env = dict(os.environ, HOST="127.0.0.1", PORT=str(port()), **setting)
    result = subprocess.run([str(app / "build" / app.name)], cwd=app, env=env,
                            text=True, capture_output=True, timeout=10)
    assert result.returncode == 1, (result.returncode, result.stderr)
    assert next(iter(setting)) in result.stderr, result.stderr
    print(f"ok   {app.name}: startup error still exits with its error and code 1")


def build(work, backend):
    name = f"health-{backend}"
    subprocess.run([str(PUNK), "new", "server", "--db", backend, name], cwd=work, check=True)
    app = work / name
    initial = subprocess.run([str(PUNK), "check", "--schema", "src/Main.punk"],
                             cwd=app, text=True, capture_output=True, check=True)
    assert ".punk/capabilities.json is up to date" in initial.stdout, initial.stdout
    if backend == "mongo":
        with (app / "punk.toml").open("a") as f:
            f.write('\n[server]\nliveness = "/health/live"\nreadiness = "/health/ready"\n')
    subprocess.run([str(PUNK), "check", "--schema", "src/Main.punk"], cwd=app, check=True)
    subprocess.run([str(PUNK), "build"], cwd=app, check=True)
    return app


def postgres(work, url):
    name = "health_" + uuid.uuid4().hex[:16]
    password = uuid.uuid4().hex
    u = urllib.parse.urlsplit(url)
    relay = Relay((u.hostname or "127.0.0.1", u.port or 5432))
    psql = lambda sql: subprocess.run(["psql", "-XqAt", url, "-v", "ON_ERROR_STOP=1", "-c", sql], check=True, stdout=subprocess.DEVNULL)
    holder = None
    try:
        psql(f"CREATE ROLE {name} LOGIN PASSWORD '{password}'")
        psql(f"CREATE DATABASE {name}")
        owner = urllib.parse.urlunsplit(u._replace(path="/" + name))
        holder = subprocess.Popen(["psql", "-XqAt", owner, "-v", "ON_ERROR_STOP=1"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        holder.stdin.write("SELECT pg_advisory_lock(707275);\n\\echo locked\n")
        holder.stdin.flush()
        wait_for(lambda: holder.stdout.readline().strip() == "locked")
        app = build(work, "postgres")
        exercise(app, {"DATABASE_OWNER_URL": url_at(url, relay.port, name),
                       "DATABASE_URL": url_at(url, relay.port, name, name, password)}, relay,
                 lambda: (holder.terminate(), holder.wait(timeout=5)))
        failed_startup(app, {"DATABASE_OWNER_URL": "not a database URL"})
    finally:
        if holder is not None:
            holder.terminate()
            holder.wait(timeout=5)
        relay.close()
        psql(f"DROP DATABASE IF EXISTS {name} WITH (FORCE)")
        psql(f"DROP ROLE IF EXISTS {name}")


def mongo(work, url):
    u = urllib.parse.urlsplit(url)
    relay = Relay((u.hostname or "127.0.0.1", u.port or 27017))
    try:
        app = build(work, "mongo")
        relay.switch(False)
        # The empty scaffold declares Mongo but uses no collections. Its startup
        # schema check and readiness ping must still require the database.
        exercise(app, {"MONGO_URL": url_at(url, relay.port, mongo=True),
                       "MONGO_DATABASE": "health_" + uuid.uuid4().hex}, relay,
                 lambda: relay.switch(True))
        failed_startup(app, {"MONGO_URL": "not a database URL"})
    finally:
        relay.close()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="punk-health-") as temp:
        work = Path(temp).resolve()
        route_collisions(work)
        for backend, variable in [(postgres, "PUNK_TEST_POSTGRES"), (mongo, "PUNK_TEST_MONGO")]:
            url = os.environ.get(variable)
            if url:
                backend(work, url)
            elif os.environ.get("PUNK_REQUIRE_" + variable.removeprefix("PUNK_TEST_")):
                raise SystemExit(f"set {variable} for required health integration tests")
            else:
                print(f"skip {backend.__name__} probes: {variable} is unset")
