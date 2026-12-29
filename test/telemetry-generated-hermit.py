#!/usr/bin/env python3
"""Boot an unmodified generated HTTP host and flush real App request spans."""
import http.client
import http.server
import json
import os
import pathlib
import shlex
import socket
import subprocess
import sys
import tempfile
import threading
import time

TOKEN = "generated-hermit-private-token"


def port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def request(address, path):
    client = http.client.HTTPConnection("127.0.0.1", address, timeout=1)
    try:
        client.request("GET", path, headers={"traceparent": "00-" + "ab" * 16 + "-" + "cd" * 8 + "-01"})
        response = client.getresponse()
        response.read()
        return response.status
    finally:
        client.close()


def main():
    loader, binary, secrets = [str(pathlib.Path(value).resolve()) for value in sys.argv[1:]]
    sent, auth = [], []

    class Collector(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_POST(self):
            sent.append((self.path, json.loads(self.rfile.read(int(self.headers["Content-Length"])))))
            auth.append(self.headers.get("x-collector-token") == TOKEN)
            self.send_response(200)
            self.send_header("Content-Length", "2")
            self.end_headers()
            self.wfile.write(b"{}")

    receiver = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Collector)
    thread = threading.Thread(target=receiver.serve_forever, daemon=True)
    thread.start()
    try:
        with tempfile.TemporaryDirectory(prefix="punk-generated-hermit-") as temporary:
            work = pathlib.Path(temporary)
            sock, ready = work / "secret.sock", work / "ready"
            with (work / "secrets.log").open("wb") as log:
                helper = subprocess.Popen([secrets, "serve", "--ready-file", str(ready), str(sock)], stdin=subprocess.PIPE, stdout=log, stderr=log)
                bundle = {"OTEL_EXPORTER_OTLP_ENDPOINT": f"http://10.0.2.2:{receiver.server_port}", "OTEL_ALLOW_PRIVATE_ENDPOINT": "true", "OTEL_EXPORTER_OTLP_HEADERS": f"x-collector-token={TOKEN}"}
                helper.stdin.write(b"".join(f"{key}={value}\0".encode() for key, value in bundle.items()))
                helper.stdin.close()
                guest = None
                try:
                    deadline = time.monotonic() + 5
                    while not ready.exists() and time.monotonic() < deadline:
                        assert helper.poll() is None, "secret helper exited"
                        time.sleep(0.02)
                    assert ready.exists(), "secret helper never became ready"
                    bridge = work / "bridge"
                    bridge.write_text(f"#!/bin/sh\nexec {shlex.quote(secrets)} bridge {shlex.quote(str(sock))}\n")
                    bridge.chmod(0o700)
                    app_port = port()
                    args = ["qemu-system-x86_64"]
                    if os.access("/dev/kvm", os.R_OK | os.W_OK):
                        args += ["-enable-kvm"]
                    args += ["-cpu", "qemu64,apic,fsgsbase,fxsr,rdrand,rdseed,rdtscp,xsave,xsaveopt", "-smp", "1", "-m", "256M", "-display", "none", "-serial", "stdio", "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04", "-kernel", loader, "-initrd", binary, "-append", "env=PORT=8080 env=PUNK_SECRETS_URL=http://10.0.2.100/secrets", "-netdev", f"user,id=net0,hostfwd=tcp:127.0.0.1:{app_port}-:8080,guestfwd=tcp:10.0.2.100:80-cmd:{shlex.quote(str(bridge))}", "-device", "virtio-net-pci,netdev=net0,disable-legacy=on"]
                    assert all(value not in " ".join(args) for value in bundle.values())
                    with (work / "serial.log").open("wb") as serial:
                        guest = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=serial, stderr=serial)
                        deadline = time.monotonic() + 60
                        while time.monotonic() < deadline:
                            assert guest.poll() is None, "generated guest stopped during startup"
                            try:
                                if request(app_port, "/readyz") == 200:
                                    break
                            except OSError:
                                pass
                            time.sleep(0.05)
                        else:
                            raise AssertionError("generated guest did not become ready")
                        assert request(app_port, "/livez") == 200
                        assert request(app_port, "/hello") == 200
                        assert request(app_port, "/users/private@example.test?q=private-query") == 404
                        started = time.monotonic()
                        guest.communicate(input=b"punk-microvm: shutdown\n", timeout=6)
                        assert guest.returncode == 3, "generated guest did not exit successfully"
                        assert time.monotonic() - started < 5
                    logs = (work / "serial.log").read_text(errors="replace")
                    assert "panicked" not in logs
                    for value in (TOKEN, "private@example.test", "private-query"):
                        assert value not in logs and value not in json.dumps(sent), "private input reached telemetry/logs"
                    spans = [span for path, data in sent if path == "/v1/traces" for resource in data["resourceSpans"] for scope in resource["scopeSpans"] for span in scope["spans"]]
                    assert len(spans) == 2, "generated guest did not export exactly two app requests"
                    assert auth and all(auth), "generated guest did not use secret-channel headers"
                    assert all(span["traceId"] in logs and span["spanId"] in logs for span in spans)
                    totals = [sum(int(point["asInt"]) for point in metric["sum"]["dataPoints"]) for path, data in sent if path == "/v1/metrics" for resource in data["resourceMetrics"] for scope in resource["scopeMetrics"] for metric in scope["metrics"] if metric["name"] == "punk.http.requests"]
                    assert totals and totals[-1] == 2, "generated guest RED counts include probes or miss app requests"
                    assert not sock.exists(), "one-shot secret channel was not revoked"
                    print("telemetry-generated-hermit: actual App export, secret channel, probes, privacy and shutdown passed")
                except BaseException:
                    if (work / "serial.log").exists():
                        print((work / "serial.log").read_text(errors="replace")[-4000:].replace(TOKEN, "[redacted]"), file=sys.stderr)
                    raise
                finally:
                    if guest is not None and guest.poll() is None:
                        guest.kill()
                        guest.wait(timeout=5)
                    if helper.poll() is None:
                        helper.terminate()
                    helper.wait(timeout=5)
    finally:
        receiver.shutdown()
        receiver.server_close()
        thread.join(timeout=3)


if __name__ == "__main__":
    main()
