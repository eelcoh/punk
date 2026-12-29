#!/usr/bin/env python3
"""Count actual generated HMAC checks without secret spans or input metadata."""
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

ROOT = pathlib.Path(__file__).resolve().parents[1]
PUNK = ROOT / "zig-out/bin/punk"
KEY = "private-signing-key-with-at-least-32-bytes"
helpers = runpy.run_path(str(ROOT / "test/telemetry-queries.py"))
command, port, request = [helpers[name] for name in ("command", "port", "request")]


def run():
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
        with tempfile.TemporaryDirectory(prefix="punk-telemetry-verification-") as temporary:
            app = pathlib.Path(temporary) / "app"
            command([PUNK, "new", "server", "telemetry-verification-test", app])
            manifest = app / "punk.toml"
            manifest.write_text(manifest.read_text() + "\n[telemetry]\notlp = true\n")
            (app / "src/Main.punk").write_text((ROOT / "test/fixtures/telemetry-verification/Main.punk").read_text())
            # This is the app's ordinary signing-key startup setting, not a
            # telemetry setting or any custom instrumentation in its wiring.
            wiring = app / ".punk/host/src/lib.rs"
            source = wiring.read_text()
            needle = "pub const SETTINGS: &[&str] = &[];"
            assert source.count(needle) == 1
            wiring.write_text(source.replace(needle, 'pub const SETTINGS: &[&str] = &["VERIFY_KEY"];'))
            command([PUNK, "fmt", "src/Main.punk"], app)
            command([PUNK, "check", "--schema", "src/Main.punk"], app)
            command([PUNK, "check", "--json", "src/Main.punk"], app)
            command([PUNK, "build"], app)
            binary = app / "build/telemetry-verification-test"
            base = {key: value for key, value in os.environ.items() if not key.startswith("OTEL_")}
            base.update({"HOST": "127.0.0.1", "VERIFY_KEY": KEY})

            def serve(telemetry):
                listen = port()
                with (app / "server.log").open("wb") as log:
                    process = subprocess.Popen([str(binary)], env={**base, "PORT": str(listen), **telemetry}, stdout=log, stderr=log)
                    try:
                        until = time.monotonic() + 15
                        while time.monotonic() < until:
                            assert process.poll() is None, "generated verification host exited"
                            try:
                                if request(listen, "/readyz")[0] == 200:
                                    break
                            except OSError:
                                pass
                            time.sleep(0.02)
                        else:
                            raise AssertionError("generated verification host did not become ready")
                        assert request(listen, "/livez")[0] == 200
                        for path, status in [("/accept", 200), ("/reject", 401), ("/accept", 200), ("/reject", 401), ("/matches", 401)]:
                            assert request(listen, path + "?private-query", "POST", "private-message")[0] == status
                        if not telemetry:
                            tasks = pathlib.Path(f"/proc/{process.pid}/task")
                            if tasks.exists():
                                assert all((task / "comm").read_text().strip() != "punk-otel" for task in tasks.iterdir())
                        process.send_signal(signal.SIGTERM)
                        assert process.wait(timeout=5) == 0
                    finally:
                        if process.poll() is None:
                            process.kill()
                            process.wait()
                return (app / "server.log").read_text()

            logs = serve({"OTEL_EXPORTER_OTLP_ENDPOINT": f"http://127.0.0.1:{receiver.server_port}", "OTEL_ALLOW_PRIVATE_ENDPOINT": "true"})
            spans = [span for path, data in payloads if path == "/v1/traces"
                     for resource in data["resourceSpans"] for scope in resource["scopeSpans"] for span in scope["spans"]]
            assert len(spans) == 5 and all(span["name"] == "HTTP request" for span in spans), "secret checks/signing/matches must create no spans"
            assert all(span["traceId"] in logs and span["spanId"] in logs for span in spans)
            metrics = [metric for path, data in payloads if path == "/v1/metrics"
                       for resource in data["resourceMetrics"] for scope in resource["scopeMetrics"] for metric in scope["metrics"]]
            secret = [metric for metric in metrics if metric["name"] == "punk.secret.verifications"][-1]
            outcomes = {}
            for point in secret["sum"]["dataPoints"]:
                assert len(point["attributes"]) == 1
                attr = point["attributes"][0]
                assert attr["key"] == "outcome"
                outcomes[attr["value"]["stringValue"]] = int(point["asInt"])
            assert outcomes == {"accepted": 2, "rejected": 2}, "signing, secret reads and pure matches must not count"
            requests = [metric for metric in metrics if metric["name"] == "punk.http.requests"][-1]
            assert sum(int(point["asInt"]) for point in requests["sum"]["dataPoints"]) == 5
            for private in [KEY, "VERIFY_KEY", "private-message", "private-query", "private-auth", "private-cookie", "private-does-not-match"]:
                assert private not in logs and private not in json.dumps(payloads), "secret material reached telemetry/logs"
            before = len(payloads)
            serve({})
            assert len(payloads) == before, "unset endpoint must not export verification counters"
            print("telemetry-verification: generated outcomes, no secret spans, privacy, pure/signing exclusion and disabled path passed")
    finally:
        receiver.shutdown()
        receiver.server_close()
        worker.join(timeout=2)


if __name__ == "__main__":
    run()
