#!/usr/bin/env python3
"""Correlate real generated Postgres requests/queries without exporting data."""
import http.client
import http.server
import json
import os
import pathlib
import re
import signal
import socket
import subprocess
import tempfile
import threading
import time
import urllib.parse
import uuid

ROOT = pathlib.Path(__file__).resolve().parents[1]
PUNK = ROOT / "zig-out/bin/punk"
PRIVATE = ["private-value-a", "private-value-b", "private-query", "private-cookie", "private-auth"]


def command(args, cwd=ROOT, **kwargs):
    subprocess.run([str(x) for x in args], cwd=cwd, check=True, **kwargs)


def port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def request(listen, path, method="GET", data=None):
    connection = http.client.HTTPConnection("127.0.0.1", listen, timeout=3)
    try:
        connection.request(method, path, body=data, headers={
            "content-type": "application/json", "authorization": "private-auth",
            "cookie": "private-cookie",
        })
        response = connection.getresponse()
        return response.status, response.read()
    finally:
        connection.close()


def attributes(span):
    return {item["key"]: item["value"].get("stringValue") for item in span["attributes"]}


def assert_pool_metrics(payloads, backend):
    metrics = [metric for path, data in payloads if path == "/v1/metrics"
               for resource in data["resourceMetrics"] for scope in resource["scopeMetrics"] for metric in scope["metrics"]]
    pool = [metric for metric in metrics if metric["name"] == "punk.db.pool_wait_ms"][-1]
    points = pool["histogram"]["dataPoints"]
    assert len(points) == 2, "pool labels must stay bounded to the two backends"
    counts = {}
    for point in points:
        assert len(point["attributes"]) == 1
        assert point["attributes"][0]["key"] == "db.system"
        counts[attributes(point)["db.system"]] = int(point["count"])
        assert sum(int(count) for count in point["bucketCounts"]) == int(point["count"])
        assert float(point["sum"]) >= 0
    assert set(counts) == {"postgresql", "mongodb"}
    assert counts[backend] > 0, "real pool checkouts must reach the installed host recorder"
    assert counts["mongodb" if backend == "postgresql" else "postgresql"] == 0


def run():
    url = os.environ.get("PUNK_TEST_POSTGRES")
    if not url:
        if os.environ.get("PUNK_REQUIRE_POSTGRES") == "1":
            raise AssertionError("telemetry-queries: PUNK_TEST_POSTGRES is required")
        print("telemetry-queries: skipped (set PUNK_TEST_POSTGRES)")
        return
    name = "punk_otel_" + uuid.uuid4().hex[:16]
    password = uuid.uuid4().hex
    parsed = urllib.parse.urlsplit(url)
    owner = urllib.parse.urlunsplit(parsed._replace(path="/" + name))
    authority = f"{name}:{password}@{parsed.hostname or '127.0.0.1'}:{parsed.port or 5432}"
    app_url = urllib.parse.urlunsplit(parsed._replace(netloc=authority, path="/" + name))
    payloads = []

    def sql(text):
        command(["psql", "-XqAt", url, "-v", "ON_ERROR_STOP=1", "-c", text], stdout=subprocess.DEVNULL)

    class Receiver(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_POST(self):
            payloads.append((self.path, json.loads(self.rfile.read(int(self.headers["Content-Length"])))))
            self.send_response(200)
            self.send_header("Content-Length", "2")
            self.end_headers()
            self.wfile.write(b"{}")

    receiver = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Receiver)
    worker = threading.Thread(target=receiver.serve_forever, daemon=True)
    worker.start()
    try:
        sql(f"CREATE ROLE {name} LOGIN PASSWORD '{password}'")
        sql(f"CREATE DATABASE {name}")
        with tempfile.TemporaryDirectory(prefix="punk-telemetry-queries-") as temporary:
            app = pathlib.Path(temporary) / "app"
            command([PUNK, "new", "server", "--db", "postgres", "telemetry-query-test", app])
            fixture = ROOT / "test/fixtures/postgres-smoke"
            manifest = (fixture / "punk.toml").read_text().replace('name = "pg-smoke"', 'name = "telemetry-query-test"')
            (app / "punk.toml").write_text(manifest + "\n[telemetry]\notlp = true\n")
            source = (fixture / "src/Main.punk").read_text().replace('Log.info! "${req.method} ${req.path}"', 'Log.info! "request"')
            (app / "src/Main.punk").write_text(source)
            command([PUNK, "fmt", "src/Main.punk"], app)
            command([PUNK, "check", "--schema", "src/Main.punk"], app)
            command([PUNK, "check", "--json", "src/Main.punk"], app)
            command([PUNK, "build"], app)
            binary = app / "build/telemetry-query-test"
            base = {key: value for key, value in os.environ.items() if not key.startswith("OTEL_")}
            base.update({"HOST": "127.0.0.1", "DATABASE_OWNER_URL": owner, "DATABASE_URL": app_url})

            def serve(telemetry, exercise):
                listen = port()
                with (app / "server.log").open("wb") as log:
                    process = subprocess.Popen([str(binary)], env={**base, "PORT": str(listen), **telemetry}, stdout=log, stderr=log)
                    try:
                        until = time.monotonic() + 20
                        while time.monotonic() < until:
                            assert process.poll() is None, (app / "server.log").read_text()
                            try:
                                if request(listen, "/readyz")[0] == 200:
                                    break
                            except OSError:
                                pass
                            time.sleep(0.05)
                        else:
                            raise AssertionError("generated Postgres host did not become ready")
                        exercise(listen, process)
                        process.send_signal(signal.SIGTERM)
                        assert process.wait(timeout=5) == 0
                    finally:
                        if process.poll() is None:
                            process.kill()
                            process.wait()
                return (app / "server.log").read_text()

            def exercise(listen, _):
                ids = []
                for private in PRIVATE[:2]:
                    status, body = request(listen, "/items?token=private-query", "POST", json.dumps({"name": private}))
                    assert status == 201, body
                    ids.append(json.loads(body)["id"])
                assert request(listen, "/items")[0] == 200
                for item, private in zip(ids, PRIVATE[:2]):
                    status, body = request(listen, "/items/" + item)
                    assert status == 200 and json.loads(body)["name"] == private
                command(["psql", "-XqAt", owner, "-v", "ON_ERROR_STOP=1", "-c", f"REVOKE SELECT ON items FROM {name}"], stdout=subprocess.DEVNULL)
                assert request(listen, "/items")[0] == 503
                PRIVATE.extend(ids)

            logs = serve({"OTEL_EXPORTER_OTLP_ENDPOINT": f"http://127.0.0.1:{receiver.server_port}",
                          "OTEL_ALLOW_PRIVATE_ENDPOINT": "true"}, exercise)
            spans = [span for path, data in payloads if path == "/v1/traces"
                     for resource in data["resourceSpans"] for scope in resource["scopeSpans"] for span in scope["spans"]]
            roots = {span["spanId"]: span for span in spans if span["name"] == "HTTP request"}
            queries = [span for span in spans if span["name"] == "database query"]
            assert len(roots) == len(queries) == 6, "each app request needs one query child; probes/startup need none"
            query_ids = []
            for query in queries:
                root = roots[query["parentSpanId"]]
                assert query["traceId"] == root["traceId"] and query["spanId"] != root["spanId"]
                assert int(root["startTimeUnixNano"]) <= int(query["startTimeUnixNano"]) <= int(query["endTimeUnixNano"]) <= int(root["endTimeUnixNano"])
                attrs = attributes(query)
                assert attrs["db.system"] == "postgresql"
                assert attrs["db.operation.name"] in ["select", "insert"]
                assert re.fullmatch("[0-9a-f]{16}", attrs["punk.query.id"])
                query_ids.append(attrs["punk.query.id"])
                assert root["traceId"] in logs and root["spanId"] in logs
            assert len(set(query_ids)) == 3, "insert/list/find shapes must each have one stable ID across different values"
            assert sum(attributes(query).get("error.type") == "database" for query in queries) == 1
            assert_pool_metrics(payloads, "postgresql")
            encoded = json.dumps(payloads)
            for private in [*PRIVATE, password, "SELECT ", "INSERT INTO "]:
                assert private not in encoded, "private data reached OTLP"
            before = len(payloads)

            def disabled(listen, process):
                assert request(listen, "/items")[0] == 200
                tasks = pathlib.Path(f"/proc/{process.pid}/task")
                if tasks.exists():
                    assert all((task / "comm").read_text().strip() != "punk-otel" for task in tasks.iterdir())

            command(["psql", "-XqAt", owner, "-v", "ON_ERROR_STOP=1", "-c", f"GRANT SELECT ON items TO {name}"], stdout=subprocess.DEVNULL)
            serve({}, disabled)
            assert len(payloads) == before, "unset endpoint must not export queries"
            print("telemetry-queries: real request/query correlation, shape IDs, failures, privacy and disabled path passed")
    finally:
        receiver.shutdown()
        receiver.server_close()
        worker.join(timeout=3)
        sql(f"DROP DATABASE IF EXISTS {name} WITH (FORCE)")
        sql(f"DROP ROLE IF EXISTS {name}")


if __name__ == "__main__":
    run()
