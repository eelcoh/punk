#!/usr/bin/env python3
"""Exercise Mongo child spans through the real generated native host."""
import http.server
import json
import os
import pathlib
import runpy
import signal
import subprocess
import tempfile
import threading
import time
import uuid

ROOT = pathlib.Path(__file__).resolve().parents[1]
PUNK = ROOT / "zig-out/bin/punk"
# Share the existing generated-host HTTP/command helpers; its main is not run.
helpers = runpy.run_path(str(ROOT / "test/telemetry-queries.py"))
command, port, request, attributes = [helpers[name] for name in ("command", "port", "request", "attributes")]
assert_pool_metrics = helpers["assert_pool_metrics"]


def run():
    url = os.environ.get("PUNK_TEST_MONGO")
    if not url:
        if os.environ.get("PUNK_REQUIRE_MONGO") == "1":
            raise AssertionError("telemetry-mongo: PUNK_TEST_MONGO is required")
        print("telemetry-mongo: skipped (set PUNK_TEST_MONGO)")
        return
    payloads = []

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
        with tempfile.TemporaryDirectory(prefix="punk-telemetry-mongo-") as temporary:
            app = pathlib.Path(temporary) / "app"
            command([PUNK, "new", "server", "--db", "mongo", "telemetry-mongo-test", app])
            manifest = app / "punk.toml"
            manifest.write_text(manifest.read_text().replace("collections = []", 'collections = ["private_collection"]') + "\n[telemetry]\notlp = true\n")
            (app / "src/Main.punk").write_text((ROOT / "test/fixtures/telemetry-mongo/Main.punk").read_text())
            command([PUNK, "fmt", "src/Main.punk"], app)
            command([PUNK, "check", "--schema", "src/Main.punk"], app)
            command([PUNK, "check", "--json", "src/Main.punk"], app)
            command([PUNK, "build"], app)
            binary = app / "build/telemetry-mongo-test"
            base = {key: value for key, value in os.environ.items() if not key.startswith("OTEL_")}
            base.update({"HOST": "127.0.0.1", "MONGO_URL": url, "MONGO_DATABASE": "punk_otel_" + uuid.uuid4().hex})

            def serve(telemetry, exercise):
                listen = port()
                with (app / "server.log").open("wb") as log:
                    process = subprocess.Popen([str(binary)], env={**base, "PORT": str(listen), **telemetry}, stdout=log, stderr=log)
                    try:
                        until = time.monotonic() + 30
                        while time.monotonic() < until:
                            assert process.poll() is None, (app / "server.log").read_text()
                            try:
                                if request(listen, "/readyz")[0] == 200:
                                    break
                            except OSError:
                                pass
                            time.sleep(0.05)
                        else:
                            raise AssertionError("generated Mongo host did not become ready")
                        exercise(listen, process)
                        process.send_signal(signal.SIGTERM)
                        assert process.wait(timeout=5) == 0
                    finally:
                        if process.poll() is None:
                            process.kill()
                            process.wait()
                return (app / "server.log").read_text()

            def exercise(listen, _):
                assert request(listen, "/insert?private-query", "POST", "private-value-a")[0] == 201
                assert request(listen, "/insert", "POST", "private-value-a")[0] == 503
                assert request(listen, "/new", "POST", "private-value-a")[0] == 200
                assert request(listen, "/transaction", "POST", "private-value-b")[0] == 200
                assert request(listen, "/read") == (200, b"2")
                assert request(listen, "/cleanup") == (200, b"2")

            logs = serve({"OTEL_EXPORTER_OTLP_ENDPOINT": f"http://127.0.0.1:{receiver.server_port}",
                          "OTEL_ALLOW_PRIVATE_ENDPOINT": "true"}, exercise)
            spans = [span for path, data in payloads if path == "/v1/traces"
                     for resource in data["resourceSpans"] for scope in resource["scopeSpans"] for span in scope["spans"]]
            roots = {span["spanId"]: span for span in spans if span["name"] == "HTTP request"}
            children = [span for span in spans if span["name"] == "database query"]
            assert len(roots) == 6 and len(children) == 7, "transaction request must include two children; probes/startup none"
            operations = []
            for child in children:
                root = roots[child["parentSpanId"]]
                assert child["traceId"] == root["traceId"]
                assert child["spanId"] != root["spanId"]
                assert int(root["startTimeUnixNano"]) <= int(child["startTimeUnixNano"]) <= int(child["endTimeUnixNano"]) <= int(root["endTimeUnixNano"])
                attrs = attributes(child)
                assert attrs["db.system"] == "mongodb" and "punk.query.id" not in attrs
                operations.append(attrs["db.operation.name"])
                assert root["traceId"] in logs and root["spanId"] in logs
            assert sorted(operations) == sorted(["insert"] * 4 + ["count", "select", "delete"])
            assert sum(attributes(child).get("error.type") == "database" for child in children) == 1
            assert_pool_metrics(payloads, "mongodb")
            encoded = json.dumps(payloads)
            for private in ["private_collection", "private_field", "private-value", "private-query", "private-auth", "private-cookie"]:
                assert private not in encoded, "private input reached OTLP"
            before = len(payloads)

            def disabled(listen, process):
                assert request(listen, "/read") == (200, b"0")
                tasks = pathlib.Path(f"/proc/{process.pid}/task")
                if tasks.exists():
                    assert all((task / "comm").read_text().strip() != "punk-otel" for task in tasks.iterdir())

            serve({}, disabled)
            assert len(payloads) == before
            print("telemetry-mongo: real child spans, transaction, duplicate handling, privacy and disabled path passed")
    finally:
        receiver.shutdown()
        receiver.server_close()
        worker.join(timeout=3)


if __name__ == "__main__":
    run()
