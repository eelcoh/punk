#!/usr/bin/env python3
"""Boot the actual OTLP worker/transport on Hermit against the pinned Collector."""
import os
import pathlib
import shlex
import socket
import subprocess
import sys
import tempfile
import threading
import time

TOKEN = "hermit-fixture-private-token"


def main():
    engine, container, address, loader, binary, secrets_bin = sys.argv[1:]
    collector_port = int(address.rsplit(":", 1)[1])
    loader, binary, secrets_bin = (str(pathlib.Path(p).resolve()) for p in (loader, binary, secrets_bin))
    stop = threading.Event()
    accepted = threading.Event()
    received_auth = threading.Event()
    listener = socket.socket()
    listener.bind(("127.0.0.1", 0))
    listener.listen(1)
    listener.settimeout(0.1)
    stall_port = listener.getsockname()[1]

    def stalled_receiver():
        while not stop.is_set():
            try:
                connection, _ = listener.accept()
                break
            except socket.timeout:
                continue
            except OSError:
                return
        else:
            return
        with connection:
            connection.settimeout(2)
            wire = b""
            try:
                while b"\r\n\r\n" not in wire and len(wire) < 65536:
                    chunk = connection.recv(4096)
                    if not chunk:
                        return
                    wire += chunk
            except OSError:
                return
            if f"x-collector-token: {TOKEN}\r\n".encode() in wire:
                received_auth.set()
            accepted.set()
            # Keep the connection open with no response longer than the guest
            # deadline. Cleanup releases it; no timing-sensitive late reply.
            stop.wait(15)

    app_listener = socket.socket()
    app_listener.bind(("127.0.0.1", 0))
    app_listener.listen(2)
    app_listener.settimeout(0.1)
    app_port = app_listener.getsockname()[1]
    app_completed = threading.Event()

    def concurrent_app_receiver():
        connections = []
        try:
            # Neither request gets a response until both connections exist.
            # A globally serialized Client therefore cannot pass this test.
            while len(connections) < 2 and not stop.is_set():
                try:
                    connection, _ = app_listener.accept()
                    connections.append(connection)
                except socket.timeout:
                    continue
                except OSError:
                    return
            if len(connections) != 2:
                return
            for connection in connections:
                connection.settimeout(2)
                wire = b""
                while b"\r\n\r\n" not in wire and len(wire) < 65536:
                    chunk = connection.recv(4096)
                    if not chunk:
                        return
                    wire += chunk
                if b"\r\n\r\n" not in wire:
                    return
            for connection in connections:
                connection.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
            app_completed.set()
        except OSError:
            return
        finally:
            for connection in connections:
                connection.close()

    app_server = threading.Thread(target=concurrent_app_receiver, daemon=True)
    app_server.start()
    server = threading.Thread(target=stalled_receiver, daemon=True)
    server.start()
    try:
        with tempfile.TemporaryDirectory(prefix="punk-telemetry-hermit-") as temporary:
            work = pathlib.Path(temporary)
            secret_socket, ready = work / "secrets.sock", work / "ready"
            secret_log = (work / "secret.log").open("wb")
            secret_server = subprocess.Popen(
                [secrets_bin, "serve", "--ready-file", str(ready), str(secret_socket)],
                stdin=subprocess.PIPE, stdout=secret_log, stderr=secret_log,
            )
            secret_server.stdin.write(f"OTEL_EXPORTER_OTLP_HEADERS=x-collector-token={TOKEN}\0".encode())
            secret_server.stdin.close()
            try:
                for _ in range(100):
                    if ready.exists():
                        break
                    if secret_server.poll() is not None:
                        raise AssertionError("secret helper stopped before becoming ready")
                    time.sleep(0.05)
                else:
                    raise AssertionError("secret helper did not become ready")
                bridge = work / "bridge"
                bridge.write_text(f"#!/bin/sh\nexec {shlex.quote(secrets_bin)} bridge {shlex.quote(str(secret_socket))}\n")
                bridge.chmod(0o700)
                command = ["qemu-system-x86_64"]
                if os.access("/dev/kvm", os.R_OK | os.W_OK):
                    command += ["-enable-kvm"]
                command += [
                    "-cpu", "qemu64,apic,fsgsbase,fxsr,rdrand,rdseed,rdtscp,xsave,xsaveopt",
                    "-smp", "1", "-m", "256M", "-display", "none", "-serial", "stdio",
                    "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
                    "-kernel", loader, "-initrd", binary,
                    "-append", f"env=PUNK_SECRETS_URL=http://10.0.2.100/secrets env=OTEL_EXPORTER_OTLP_ENDPOINT=http://10.0.2.2:{collector_port} env=STALL_ENDPOINT=http://10.0.2.2:{stall_port} env=APP_ENDPOINT=http://10.0.2.2:{app_port}",
                    "-netdev", f"user,id=net0,guestfwd=tcp:10.0.2.100:80-cmd:{shlex.quote(str(bridge))}",
                    "-device", "virtio-net-pci,netdev=net0,disable-legacy=on",
                ]
                assert TOKEN not in " ".join(command), "authentication reached QEMU command line"
                try:
                    vm = subprocess.run(command, capture_output=True, timeout=90)
                    serial = (vm.stdout + vm.stderr).decode("utf-8", errors="replace")
                except subprocess.TimeoutExpired as error:
                    serial = ((error.stdout or b"") + (error.stderr or b"")).decode("utf-8", errors="replace")
                    print(serial[-8000:].replace(TOKEN, "[redacted]"), file=sys.stderr)
                    raise AssertionError("Hermit telemetry fixture timed out") from None
                if "telemetry-hermit: ok" not in serial:
                    print(serial[-8000:].replace(TOKEN, "[redacted]"), file=sys.stderr)
                    raise AssertionError("Hermit fixture did not complete")
                assert TOKEN not in serial, "authentication reached guest logs"
                assert "trace_id=abababababababababababababababab span_id=cdcdcdcdcdcdcdcd" in serial, "host subscriber did not correlate the typed guest log"
                assert "sanitized Hermit host log" in serial, "host fmt logger was not installed"
                assert "sanitized legacy Hermit log" in serial, "legacy log bridge was not installed"
                assert serial.count("trace_id=abababababababababababababababab span_id=cdcdcdcdcdcdcdcd") == 2, "both log APIs must retain the typed context"
                assert "Command line:" not in serial and "command_line:" not in serial, "kernel/loader logging must stay below Info"
                assert app_completed.is_set(), "two concurrent app exchanges did not complete"
                assert accepted.is_set(), "guest never reached the stalled receiver"
                assert received_auth.is_set(), "guest did not load collector auth from the secret channel"
                assert not secret_socket.exists(), "one-shot secret socket was not revoked"
                # Fifty calls while the first socket is stuck closing must not
                # create another connection/helper. The listener remains open.
                try:
                    extra, _ = listener.accept()
                except socket.timeout:
                    pass
                else:
                    extra.close()
                    raise AssertionError("a retry opened another connection while cleanup was pending")
                print("telemetry-hermit: real guest exported traces/metrics; app concurrency, stalled response deadline and secret channel verified")
            finally:
                if secret_server.poll() is None:
                    secret_server.terminate()
                secret_server.wait(timeout=5)
                secret_log.close()
    finally:
        stop.set()
        listener.close()
        app_listener.close()
        server.join(timeout=3)
        app_server.join(timeout=3)

    for _ in range(100):
        result = subprocess.run([engine, "logs", container], capture_output=True, text=True, check=True)
        logs = result.stdout + result.stderr
        assert TOKEN not in logs, "authentication reached Collector logs"
        if (logs.count("punk-hermit-transport-fixture") >= 2
                and "abababababababababababababababab" in logs and "cdcdcdcdcdcdcdcd" in logs):
            print("telemetry-hermit: official Collector decoded the guest's trace and metrics")
            return
        time.sleep(0.1)
    raise AssertionError("Collector did not decode Hermit trace and metrics")


if __name__ == "__main__":
    main()
