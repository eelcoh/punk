#!/usr/bin/env python3
"""Boot the actual OTLP worker/transport on Hermit against the pinned Collector."""
import os
import pathlib
import selectors
import shlex
import socket
import subprocess
import sys
import tempfile
import threading
import time

TOKEN = "hermit-fixture-private-token"


def run_guest(command):
    serial = bytearray()
    process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                               stderr=subprocess.STDOUT)
    selector = selectors.DefaultSelector()
    try:
        selector.register(process.stdout, selectors.EVENT_READ)
        until = time.monotonic() + 90
        while b"telemetry-hermit: request in flight" not in serial:
            if time.monotonic() >= until:
                raise AssertionError("Hermit fixture did not start its in-flight request")
            if not selector.select(timeout=0.1):
                continue
            chunk = os.read(process.stdout.fileno(), 4096)
            if not chunk:
                raise AssertionError("Hermit fixture exited before shutdown was requested")
            serial.extend(chunk)
        assert b"request completed" not in serial, "request did not remain in flight"
        started = time.monotonic()
        tail, _ = process.communicate(input=b"punk-microvm: shutdown\n", timeout=5)
        serial.extend(tail)
        elapsed = time.monotonic() - started
        text = serial.decode(errors="replace")
        assert process.returncode == 3, f"guest exit was not 0 (QEMU {process.returncode}): {text[-4000:].replace(TOKEN, '[redacted]')}"
        assert "panicked" not in text, text[-4000:].replace(TOKEN, "[redacted]")
        assert text.index("request completed") < text.index("shutdown flush started"), "flush preceded handler drain"
        return text, elapsed
    except BaseException:
        print(serial.decode(errors="replace")[-8000:].replace(TOKEN, "[redacted]"), file=sys.stderr)
        raise
    finally:
        selector.close()
        if process.poll() is None:
            process.kill()
        process.wait(timeout=5)
        process.stdin.close()
        process.stdout.close()


def run(mode):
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

    expected_connections = 2 if mode == "timeout" else 1
    stall_connections = []

    def stalled_receiver():
        try:
            while len(stall_connections) < expected_connections and not stop.is_set():
                try:
                    connection, _ = listener.accept()
                except socket.timeout:
                    continue
                except OSError:
                    return
                stall_connections.append(connection)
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
            # Keep both the transport-regression and shutdown-export sockets
            # silent until cleanup. No late response can make the flush pass.
            stop.wait(15)
        finally:
            for connection in stall_connections:
                connection.close()

    app_listener = socket.socket()
    app_listener.bind(("127.0.0.1", 0))
    app_listener.listen(2)
    app_listener.settimeout(0.1)
    app_port = app_listener.getsockname()[1]
    app_completed = threading.Event()
    app_progress = []

    def concurrent_app_receiver():
        connections = []
        cancelled_startup_probe = False
        try:
            # Neither request gets a response until both connections exist.
            # A globally serialized Client therefore cannot pass this test.
            while len(connections) < 2 and not stop.is_set():
                try:
                    connection, _ = app_listener.accept()
                except socket.timeout:
                    continue
                except OSError:
                    return
                app_progress.append("accepted")
                connection.settimeout(2)
                wire = b""
                try:
                    while b"\r\n\r\n" not in wire and len(wire) < 65536:
                        chunk = connection.recv(4096)
                        if not chunk:
                            app_progress.append("closed before headers")
                            break
                        wire += chunk
                except OSError:
                    app_progress.append("header read failed")
                    connection.close()
                    continue
                if b"\r\n\r\n" not in wire:
                    connection.close()
                    continue
                if wire.startswith(b"GET /warmup HTTP/"):
                    app_progress.append("warmup")
                    if not cancelled_startup_probe:
                        # A cancelled startup attempt may reach accept after its
                        # deadline. Queue an empty connection before releasing
                        # warmup so this failure mode is exercised every run.
                        with socket.create_connection(("127.0.0.1", app_port), timeout=2):
                            pass
                        cancelled_startup_probe = True
                    try:
                        with connection:
                            connection.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
                    except OSError:
                        app_progress.append("cancelled warmup response")
                    continue
                app_progress.append("concurrent request")
                connections.append(connection)
            if len(connections) != 2:
                return
            for connection in connections:
                connection.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
            app_completed.set()
        except OSError:
            return
        finally:
            app_progress.append("receiver stopped")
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
                    "-append", f"env=SHUTDOWN_TEST_MODE={mode} env=PUNK_SECRETS_URL=http://10.0.2.100/secrets env=OTEL_EXPORTER_OTLP_ENDPOINT=http://10.0.2.2:{collector_port} env=STALL_ENDPOINT=http://10.0.2.2:{stall_port} env=APP_ENDPOINT=http://10.0.2.2:{app_port}",
                    "-netdev", f"user,id=net0,guestfwd=tcp:10.0.2.100:80-cmd:{shlex.quote(str(bridge))}",
                    "-device", "virtio-net-pci,netdev=net0,disable-legacy=on",
                ]
                assert TOKEN not in " ".join(command), "authentication reached QEMU command line"
                try:
                    serial, elapsed = run_guest(command)
                except Exception:
                    print(f"app receiver progress: {app_progress}", file=sys.stderr)
                    raise
                if mode == "flush":
                    assert "telemetry-hermit: ok" in serial, "shutdown did not finish its export"
                    assert "traces and metrics exported" in serial, "shutdown did not flush"
                    assert elapsed < 3, f"successful shutdown took {elapsed:.2f}s"
                else:
                    assert "shutdown flush started" in serial, "shutdown skipped its flush"
                    assert 1.8 <= elapsed < 4, f"stalled shutdown took {elapsed:.2f}s"
                print(f"telemetry-hermit: {mode} shutdown completed in {elapsed:.2f}s (guest exit 0)")
                assert TOKEN not in serial, "authentication reached guest logs"
                assert "trace_id=abababababababababababababababab span_id=cdcdcdcdcdcdcdcd" in serial, "host subscriber did not correlate the typed guest log"
                assert "sanitized Hermit host log" in serial, "host fmt logger was not installed"
                assert "sanitized legacy Hermit log" in serial, "legacy log bridge was not installed"
                assert serial.count("trace_id=abababababababababababababababab span_id=cdcdcdcdcdcdcdcd") == 2, "both log APIs must retain the typed context"
                assert "Command line:" not in serial and "command_line:" not in serial, "kernel/loader logging must stay below Info"
                assert app_completed.is_set(), "two concurrent app exchanges did not complete"
                assert "closed before headers" in app_progress, "cancelled-startup regression probe was not handled"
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
                assert len(stall_connections) == expected_connections, "shutdown exporter did not reach the silent receiver"
                print("telemetry-hermit: drain/flush order, app concurrency, bounded retries and secret channel verified")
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
    trials = int(os.environ.get("PUNK_TELEMETRY_HERMIT_TRIALS", "1"))
    if not 1 <= trials <= 100:
        raise SystemExit("PUNK_TELEMETRY_HERMIT_TRIALS must be between 1 and 100")
    for trial in range(1, trials + 1):
        for shutdown_mode in ("flush", "timeout"):
            run(shutdown_mode)
        print(f"telemetry-hermit: trial {trial}/{trials} passed", flush=True)
