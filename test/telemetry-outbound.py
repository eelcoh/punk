#!/usr/bin/env python3
"""Correlate generated native HTTP calls with the traceparent seen by a peer."""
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
helpers = runpy.run_path(str(ROOT / "test/telemetry-queries.py"))
command, port, request = [helpers[name] for name in ("command", "port", "request")]


def run():
    payloads, received = [], []

    class Collector(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_POST(self):
            payloads.append((self.path, json.loads(self.rfile.read(int(self.headers["Content-Length"])))))
            self.send_response(200)
            self.send_header("Content-Length", "2")
            self.end_headers()
            self.wfile.write(b"{}")

    class Peer(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_POST(self):
            body = self.rfile.read(int(self.headers["Content-Length"]))
            received.append((self.headers, body))
            assert self.path == "/private-upstream?private-query"
            self.send_response(503 if body == b"private-failure" else 201)
            self.send_header("Content-Length", "16")
            self.end_headers()
            self.wfile.write(b"private-response")

    collector = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Collector)
    peer = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Peer)
    workers = [threading.Thread(target=server.serve_forever, daemon=True) for server in (collector, peer)]
    for worker in workers:
        worker.start()
    try:
        with tempfile.TemporaryDirectory(prefix="punk-telemetry-outbound-") as temporary:
            app = pathlib.Path(temporary) / "app"
            command([PUNK, "new", "server", "telemetry-outbound-test", app])
            manifest = app / "punk.toml"
            manifest.write_text(manifest.read_text().replace("log = true", "log = false") + f'\n[capabilities.http]\nallow = ["http://127.0.0.1:{peer.server_port}"]\n\n[telemetry]\notlp = true\n')
            fixture = (ROOT / "test/fixtures/telemetry-outbound/Main.punk").read_text()
            (app / "src/Main.punk").write_text(fixture.replace("PEER_PORT", str(peer.server_port)))
            # Existing outbound capability wiring, as documented in the server README.
            # The private-IP opt-in is solely for this isolated loopback test peer.
            wiring = app / ".punk/host/src/lib.rs"
            original = wiring.read_text()
            needle = "punk_server::App::new(clock, random, NoKv, settings)?.with_capabilities_json(CAPABILITIES)"
            assert needle in original
            wiring.write_text(original.replace(needle, '''let client = punk_server_http::Client::from_capabilities_json(CAPABILITIES)
        .map_err(|error| punk_server::BadSettings { problems: vec![error.to_string()] })?
        .allow_private_ips(true);
    Ok(punk_server::App::new(clock, random, NoKv, settings)?
        .with_capabilities_json(CAPABILITIES)?.with_http_client(client))'''))
            native = app / ".punk/host/src/native.rs"
            source = native.read_text()
            listen_grant = ".allow(&Grant::Listen(port))"
            assert source.count(listen_grant) == 2
            native.write_text(source.replace(listen_grant, listen_grant + f".allow(&Grant::Connect({peer.server_port}))"))
            command([PUNK, "fmt", "src/Main.punk"], app)
            command([PUNK, "check", "--schema", "src/Main.punk"], app)
            command([PUNK, "check", "--json", "src/Main.punk"], app)
            command([PUNK, "build"], app)
            binary = app / "build/telemetry-outbound-test"
            base = {key: value for key, value in os.environ.items() if not key.startswith("OTEL_")}

            def serve(extra):
                listen = port()
                with (app / "server.log").open("wb") as log:
                    process = subprocess.Popen([str(binary)], env={**base, "HOST": "127.0.0.1", "PORT": str(listen), **extra}, stdout=log, stderr=log)
                    try:
                        until = time.monotonic() + 15
                        while time.monotonic() < until:
                            assert process.poll() is None, (app / "server.log").read_text()
                            try:
                                if request(listen, "/readyz")[0] == 200:
                                    break
                            except OSError:
                                pass
                            time.sleep(0.02)
                        else:
                            raise AssertionError("generated outbound host did not become ready")
                        response = request(listen, "/private-incoming?private-query", "POST", "private-body")
                        assert response == (201, b"private-response"), (response, (app / "server.log").read_text())
                        assert request(listen, "/private-incoming", "POST", "private-failure") == (503, b"private-response")
                        process.send_signal(signal.SIGTERM)
                        assert process.wait(timeout=5) == 0
                    finally:
                        if process.poll() is None:
                            process.kill()
                            process.wait()
                return (app / "server.log").read_text()

            logs = serve({"OTEL_EXPORTER_OTLP_ENDPOINT": f"http://127.0.0.1:{collector.server_port}", "OTEL_ALLOW_PRIVATE_ENDPOINT": "true"})
            spans = [span for path, data in payloads if path == "/v1/traces"
                     for resource in data["resourceSpans"] for scope in resource["scopeSpans"] for span in scope["spans"]]
            roots = {span["spanId"]: span for span in spans if span["name"] == "HTTP request"}
            children = [span for span in spans if span["name"] == "HTTP client"]
            assert len(roots) == len(children) == len(received) == 2
            ids = set()
            for child, (headers, body) in zip(children, received):
                root = roots[child["parentSpanId"]]
                assert child["traceId"] == root["traceId"]
                assert child["spanId"] != root["spanId"] and child["spanId"] not in ids
                ids.add(child["spanId"])
                assert int(root["startTimeUnixNano"]) <= int(child["startTimeUnixNano"]) <= int(child["endTimeUnixNano"]) <= int(root["endTimeUnixNano"])
                assert headers.get_all("traceparent") == [f'00-{child["traceId"]}-{child["spanId"]}-01']
                assert headers.get("tracestate") is None and headers.get("baggage") is None
                assert headers.get("X-App") == "private-header"
                attrs = {item["key"]: item["value"] for item in child["attributes"]}
                assert attrs["server.address"] == {"stringValue": "127.0.0.1"}
                assert attrs["server.port"] == {"intValue": str(peer.server_port)}
                assert attrs["http.request.method"] == {"stringValue": "POST"}
                assert attrs["http.response.status_code"] == {"intValue": "503" if body == b"private-failure" else "201"}
                assert ("error.type" in attrs) == (body == b"private-failure")
            assert "private-" not in json.dumps(payloads)
            assert "private-" not in logs
            before = len(payloads)
            received.clear()
            logs = serve({})
            assert len(payloads) == before
            assert len(received) == 2
            assert all(headers.get("traceparent") is None and headers.get("tracestate") is None and headers.get("baggage") is None for headers, _ in received)
            assert "punk-otel-export" not in logs and "trace_id=" not in logs
            print("telemetry-outbound: parent/child IDs, peer propagation, failures, privacy and disabled path passed")
    finally:
        for server in (collector, peer):
            server.shutdown()
            server.server_close()
        for worker in workers:
            worker.join(timeout=2)


if __name__ == "__main__":
    run()
