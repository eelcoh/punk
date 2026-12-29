#!/usr/bin/env python3
"""Exercise the generated native host, feature selection and bounded flush."""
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

ROOT = pathlib.Path(__file__).resolve().parent.parent
PUNK = ROOT / "zig-out/bin/punk"
TOKEN = "startup-private-token"
PRIVATE = [TOKEN, "private@example.test", "private-body", "private-query", "private-cookie", "private-baggage"]


def command(args, cwd, **kwargs):
    subprocess.run([str(x) for x in args], cwd=cwd, check=True, **kwargs)


def port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def request(address, path, method="GET", body=None, headers=None):
    connection = http.client.HTTPConnection("127.0.0.1", address, timeout=1)
    try:
        connection.request(method, path, body=body, headers=headers or {})
        response = connection.getresponse()
        response.read()
        return response.status
    finally:
        connection.close()


def metrics(payloads, name):
    points = []
    for path, data in payloads:
        if path != "/v1/metrics":
            continue
        for resource in data["resourceMetrics"]:
            for scope in resource["scopeMetrics"]:
                for metric in scope["metrics"]:
                    if metric["name"] == name:
                        points = metric["sum"]["dataPoints"]
    return sum(int(point["asInt"]) for point in points)


def run():
    payloads = []
    authenticated = []
    stall = threading.Event()
    accepted = threading.Event()
    release = threading.Event()

    class Collector(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_POST(self):
            data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            payloads.append((self.path, data))
            authenticated.append(self.headers.get("x-collector-token") == TOKEN)
            if stall.is_set():
                accepted.set()
                release.wait(5)
                self.close_connection = True
                return
            self.send_response(200)
            self.send_header("Content-Length", "2")
            self.end_headers()
            self.wfile.write(b"{}")

    collector = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Collector)
    worker = threading.Thread(target=collector.serve_forever, daemon=True)
    worker.start()
    try:
        with tempfile.TemporaryDirectory(prefix="punk-telemetry-startup-") as temporary:
            work = pathlib.Path(temporary)
            app = work / "app"
            command([PUNK, "new", "server", "telemetry-startup", app], ROOT)
            manifest = app / "punk.toml"
            assert "[telemetry]" not in manifest.read_text(), "new server must remain opt-in"
            manifest.write_text(re.sub(r'^name = .*', 'name = "telemetry-renamed"', manifest.read_text(), flags=re.M) + '\n[telemetry]\notlp = true\n[server]\nliveness = "/alive"\nreadiness = "/ready"\n')
            command([PUNK, "fmt", "src/Main.punk"], app)
            command([PUNK, "check", "--schema", "src/Main.punk"], app)
            command([PUNK, "check", "--json", "src/Main.punk"], app)
            command([PUNK, "test"], app)
            command([PUNK, "build"], app)
            binary = app / "build/telemetry-renamed"
            base_env = {key: value for key, value in os.environ.items() if not key.startswith("OTEL_")}
            active = {
                "OTEL_EXPORTER_OTLP_ENDPOINT": f"http://127.0.0.1:{collector.server_port}",
                "OTEL_ALLOW_PRIVATE_ENDPOINT": "true",
                "OTEL_EXPORTER_OTLP_HEADERS": f"x-collector-token={TOKEN}",
            }

            def serve(extra, exercise):
                listen = port()
                log_path = work / "server.log"
                with log_path.open("wb") as log:
                    process = subprocess.Popen([str(binary)], env={**base_env, "HOST": "127.0.0.1", "PORT": str(listen), **extra}, stdout=log, stderr=log)
                    try:
                        deadline = time.monotonic() + 10
                        while time.monotonic() < deadline:
                            if process.poll() is not None:
                                raise AssertionError("generated server stopped during startup: " + log_path.read_text())
                            try:
                                if request(listen, "/ready") == 200:
                                    break
                            except OSError:
                                pass
                            time.sleep(0.02)
                        else:
                            raise AssertionError("generated server did not become ready")
                        exercise(listen, process)
                        started = time.monotonic()
                        process.send_signal(signal.SIGTERM)
                        assert process.wait(timeout=5) == 0
                        elapsed = time.monotonic() - started
                    finally:
                        if process.poll() is None:
                            process.kill()
                            process.wait()
                logs = log_path.read_text()
                for value in PRIVATE:
                    assert value not in logs, "private input reached generated host logs"
                return logs, elapsed

            def requests(listen, _):
                assert request(listen, "/alive") == 200
                assert request(listen, "/ready") == 200
                assert request(listen, "/users/private@example.test?q=private-query", "POST", b"private-body", {
                    "traceparent": "00-" + "ab" * 16 + "-" + "cd" * 8 + "-01",
                    "cookie": "private-cookie", "baggage": "private-baggage",
                }) == 404
                assert request(listen, "/hello", headers={"traceparent": "invalid"}) == 200

            logs, _ = serve(active, requests)
            spans = [span for path, data in payloads if path == "/v1/traces"
                     for resource in data["resourceSpans"] for scope in resource["scopeSpans"] for span in scope["spans"]]
            services = [attribute["value"]["stringValue"] for path, data in payloads if path == "/v1/traces" for resource in data["resourceSpans"] for attribute in resource["resource"]["attributes"] if attribute["key"] == "service.name"]
            assert services and all(name == "telemetry-renamed" for name in services), "service name must come from the project manifest"
            assert len(spans) == 2, "probes must not create spans"
            assert metrics(payloads, "punk.http.requests") == 2
            assert metrics(payloads, "punk.telemetry.invalid_traceparents") == 1
            assert authenticated and all(authenticated), "exporter did not receive host-only authentication"
            encoded = json.dumps(payloads)
            for value in PRIVATE:
                assert value not in encoded, "private input reached OTLP"
            for span in spans:
                assert span["traceId"] in logs and span["spanId"] in logs, "app logs lack trace correlation"
            assert any(span.get("links") for span in spans), "default link mode lost remote context"

            before = len(payloads)
            def disabled(listen, process):
                assert request(listen, "/hello") == 200
                tasks = pathlib.Path(f"/proc/{process.pid}/task")
                if tasks.exists():
                    assert all((task / "comm").read_text().strip() != "punk-otel" for task in tasks.iterdir()), "unset endpoint spawned an exporter"
            serve({"OTEL_SERVICE_NAME": "", "OTEL_ALLOW_PRIVATE_ENDPOINT": "invalid-but-unread"}, disabled)
            assert len(payloads) == before, "unset endpoint sent telemetry"

            with (work / "rejected.log").open("wb") as log:
                rejected = subprocess.run([str(binary)], env={**base_env, **active, "OTEL_EXPORTER_OTLP_ENDPOINT": "http://169.254.169.254/private-query"}, stdout=log, stderr=log, timeout=5)
            assert rejected.returncode != 0, "metadata collector must fail startup closed"
            for value in PRIVATE:
                assert value not in (work / "rejected.log").read_text()

            stall.set()
            def one_request(listen, _):
                assert request(listen, "/hello") == 200
            _, elapsed = serve(active, one_request)
            assert accepted.is_set(), "silent receiver was not reached"
            assert elapsed < 4, "silent collector delayed shutdown beyond the flush budget"
            record_file = app / ".punk/capabilities.json"
            record = json.loads(record_file.read_text())
            record.pop("telemetry")
            record_file.write_text(json.dumps(record))
            command([PUNK, "build"], app)
            with (work / "stale.log").open("wb") as log:
                stale = subprocess.run([str(binary)], env={**base_env, **active}, stdout=log, stderr=log, timeout=5)
            assert stale.returncode != 0, "stale declaration must not silently disable telemetry"
            assert "stale telemetry capability record" in (work / "stale.log").read_text()
            manifest.write_text(manifest.read_text().replace("otlp = true", "otlp = false"))
            command([PUNK, "check", "--schema", "src/Main.punk"], app)
            wire = subprocess.check_output(["cargo", "build", "--locked", "--features", "otel", "--message-format=json"], cwd=app / ".punk/host", text=True, env={**os.environ, "PUNK": str(PUNK)})
            artifacts = [json.loads(line) for line in wire.splitlines() if line.startswith("{")]
            binary = pathlib.Path(next(item["executable"] for item in artifacts if item.get("executable")))
            before = len(payloads)
            serve(active, disabled)
            assert len(payloads) == before, "a compiled feature must not grant undeclared telemetry egress"
            manifest.write_text(manifest.read_text().replace("otlp = false", "otlp = true"))
            missing = subprocess.run(["cargo", "check", "--locked", "--no-default-features"], cwd=app / ".punk/host", text=True, capture_output=True, env={**os.environ, "PUNK": str(PUNK)})
            assert missing.returncode != 0 and "telemetry requires the generated host's otel feature" in missing.stderr, "direct Cargo must reject a missing declared feature"
            print("telemetry-startup: generated features, export, probes, privacy, logs, no-op, fail-closed and bounded shutdown passed")
    finally:
        release.set()
        collector.shutdown()
        collector.server_close()
        worker.join(timeout=3)


if __name__ == "__main__":
    run()
