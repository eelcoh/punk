#!/usr/bin/env python3
"""Reproduce the ADR 0026 QEMU secret-channel spike.

Usage:
    python3 test/hermit-secret-spike.py [--runs 5] [--check-chardev-hang]

Builds `test/hermit-secret-spike` for `x86_64-unknown-hermit` (using Rust 1.97.1
and `HERMIT_LOG_LEVEL_FILTER=Warn`), boots it under unprivileged QEMU with
`guestfwd=tcp:10.0.2.100:80-cmd:<bridge>` backed by a `chmod 0600` one-shot Unix
domain socket, and verifies:

- zero secrets or tokens appear in `/proc/<qemu_pid>/cmdline` or the VM serial log;
- a 2 KiB JSON bundle containing `DATABASE_URL`, `DATABASE_OWNER_URL`, a fresh
  RSA-2048 `DATABASE_CLIENT_KEY` PEM, and `API_KEY` arrives intact;
- the host Unix socket is unlinked immediately after the first fetch and a second
  guest fetch receives `HTTP/1.1 410 Gone`.
"""

import argparse
import json
import os
import socket
import stat
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path


def run_cmd_bridge_trial(loader, guest, payload, secret_needles):
    tmp_dir = tempfile.mkdtemp(prefix="punk-secret-spike-")
    os.chmod(tmp_dir, 0o700)
    sock_path = os.path.join(tmp_dir, "secrets.sock")
    bridge = os.path.join(tmp_dir, "bridge.py")

    with open(bridge, "w", encoding="utf-8") as f:
        f.write(
            f"""#!/usr/bin/env python3
import os, socket, sys
req = b""
while b"\\r\\n\\r\\n" not in req and len(req) < 4096:
    chunk = os.read(0, 1024)
    if not chunk:
        break
    req += chunk
try:
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect({sock_path!r})
except OSError:
    sys.stdout.buffer.write(b"HTTP/1.1 410 Gone\\r\\nContent-Length: 0\\r\\nConnection: close\\r\\n\\r\\n")
    sys.stdout.buffer.flush()
    sys.exit(0)
s.sendall(req)
while True:
    data = s.recv(4096)
    if not data:
        break
    sys.stdout.buffer.write(data)
sys.stdout.buffer.flush()
s.close()
"""
        )
    os.chmod(bridge, 0o700)

    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(sock_path)
    os.chmod(sock_path, 0o600)
    assert stat.S_IMODE(os.stat(tmp_dir).st_mode) == 0o700
    assert stat.S_IMODE(os.stat(sock_path).st_mode) == 0o600
    srv.listen(1)
    srv.settimeout(15)

    served = threading.Event()

    def serve_once():
        try:
            conn, _ = srv.accept()
            # Revoke the socket immediately on the first accepted connection so a
            # second connection cannot race into the listen backlog.
            srv.close()
            try:
                os.unlink(sock_path)
            except FileNotFoundError:
                pass
            conn.settimeout(5)
            req = b""
            while b"\r\n\r\n" not in req and len(req) < 4096:
                chunk = conn.recv(1024)
                if not chunk:
                    break
                req += chunk
            resp = (
                f"HTTP/1.1 200 OK\r\n"
                f"Content-Type: application/json\r\n"
                f"Content-Length: {len(payload)}\r\n"
                f"Connection: close\r\n\r\n"
            ).encode("ascii") + payload
            conn.sendall(resp)
            conn.close()
            served.set()
        finally:
            try:
                srv.close()
            except OSError:
                pass
            try:
                os.unlink(sock_path)
            except FileNotFoundError:
                pass

    thread = threading.Thread(target=serve_once, daemon=True)
    thread.start()

    cmd = [
        "qemu-system-x86_64",
        "-cpu",
        "qemu64,apic,fsgsbase,fxsr,rdrand,rdseed,rdtscp,xsave,xsaveopt",
        "-smp",
        "1",
        "-m",
        "256M",
        "-display",
        "none",
        "-serial",
        "stdio",
        "-device",
        "isa-debug-exit,iobase=0xf4,iosize=0x04",
        "-kernel",
        str(loader),
        "-initrd",
        str(guest),
        "-append",
        "env=PUNK_SECRETS_URL=http://10.0.2.100/secrets",
        "-netdev",
        f"user,id=net0,guestfwd=tcp:10.0.2.100:80-cmd:{bridge}",
        "-device",
        "virtio-net-pci,netdev=net0,disable-legacy=on",
    ]
    t0 = time.monotonic()
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    try:
        time.sleep(0.05)
        proc_cmdline = ""
        cmdline_file = Path(f"/proc/{proc.pid}/cmdline")
        if cmdline_file.exists():
            proc_cmdline = cmdline_file.read_bytes().replace(b"\x00", b" ").decode("utf-8", errors="replace")
        try:
            out, _ = proc.communicate(timeout=20)
        except subprocess.TimeoutExpired as exc:
            proc.kill()
            tail, _ = proc.communicate()
            partial = (exc.output or b"") + (tail or b"")
            raise RuntimeError(
                f"QEMU timed out (served={served.is_set()}):\n"
                f"{partial.decode('utf-8', errors='replace')}"
            ) from exc
        total_ms = round((time.monotonic() - t0) * 1000.0, 2)
        thread.join(timeout=5)
        serial = out.decode("utf-8", errors="replace")

        for needle in secret_needles:
            assert needle not in proc_cmdline, f"secret leaked into QEMU cmdline: {needle}"
            assert needle not in serial, f"secret leaked into VM serial log: {needle}"
        assert not os.path.exists(sock_path), "host Unix socket was not unlinked after first fetch"
        lines = [l for l in serial.splitlines() if l.startswith("spike:")]
        assert lines, f"missing spike output:\n{serial}"
        line = lines[0]
        assert "ok=true" in line and "410 Gone" in line, f"unexpected spike line: {line}"
        assert proc.returncode == 3, f"expected isa-debug-exit rc 3 (guest exit 0), got {proc.returncode}"
        fetch_ms = float(line.split("fetch_ms=")[1].split()[0])
        return fetch_ms, total_ms, line
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.communicate()
        for p in (sock_path, bridge):
            try:
                os.unlink(p)
            except FileNotFoundError:
                pass
        try:
            os.rmdir(tmp_dir)
        except OSError:
            pass


def check_chardev_hang(loader, guest, payload):
    """Demonstrate that `-chardev socket` hangs Hermit's TCP teardown."""
    tmp_dir = tempfile.mkdtemp(prefix="punk-chardev-hang-")
    os.chmod(tmp_dir, 0o700)
    sock_path = os.path.join(tmp_dir, "secrets.sock")
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(sock_path)
    os.chmod(sock_path, 0o600)
    srv.listen(1)
    srv.settimeout(6)

    def serve():
        try:
            conn, _ = srv.accept()
            conn.settimeout(4)
            req = b""
            while b"\r\n\r\n" not in req:
                chunk = conn.recv(1024)
                if not chunk:
                    break
                req += chunk
            conn.sendall(
                f"HTTP/1.1 200 OK\r\nContent-Length: {len(payload)}\r\nConnection: close\r\n\r\n".encode()
                + payload
            )
            time.sleep(0.2)
            conn.close()
        finally:
            srv.close()
            try:
                os.unlink(sock_path)
            except FileNotFoundError:
                pass

    thread = threading.Thread(target=serve, daemon=True)
    thread.start()

    cmd = [
        "qemu-system-x86_64",
        "-cpu",
        "qemu64,apic,fsgsbase,fxsr,rdrand,rdseed,rdtscp,xsave,xsaveopt",
        "-smp",
        "1",
        "-m",
        "256M",
        "-display",
        "none",
        "-serial",
        "stdio",
        "-device",
        "isa-debug-exit,iobase=0xf4,iosize=0x04",
        "-kernel",
        str(loader),
        "-initrd",
        str(guest),
        "-append",
        "env=PUNK_SECRETS_URL=http://10.0.2.100/secrets env=SKIP_SECOND=1",
        "-chardev",
        f"socket,id=secrets,path={sock_path}",
        "-netdev",
        "user,id=net0,guestfwd=tcp:10.0.2.100:80-chardev:secrets",
        "-device",
        "virtio-net-pci,netdev=net0,disable-legacy=on",
    ]
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    hung = False
    try:
        proc.communicate(timeout=4)
    except subprocess.TimeoutExpired:
        hung = True
        proc.kill()
        proc.communicate()
    thread.join(timeout=2)
    try:
        os.unlink(sock_path)
    except FileNotFoundError:
        pass
    os.rmdir(tmp_dir)
    print(f"chardev-socket check: hung_on_tcp_close={hung}")
    assert hung, "expected -chardev socket to hang on TCP teardown"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--target-dir", default="target/ci")
    parser.add_argument("--loader", default=None)
    parser.add_argument("--check-chardev-hang", action="store_true")
    args = parser.parse_args()

    root = Path(__file__).resolve().parent.parent
    target_dir = (root / args.target_dir).resolve()
    loader = Path(args.loader).resolve() if args.loader else target_dir / "hermit-loader-x86_64-v0.5.6-warn"
    if not loader.is_file():
        sys.exit(f"missing Hermit loader at {loader}; run test/hermit.sh or pass --loader")

    env = os.environ.copy()
    env["CARGO_TARGET_DIR"] = str(target_dir)
    env["HERMIT_LOG_LEVEL_FILTER"] = "Warn"
    subprocess.run(
        [
            "rustup",
            "run",
            "1.97.1",
            "cargo",
            "build",
            "--manifest-path",
            str(root / "test/hermit-secret-spike/Cargo.toml"),
            "--release",
            "--target",
            "x86_64-unknown-hermit",
        ],
        env=env,
        check=True,
    )
    guest = target_dir / "x86_64-unknown-hermit/release/hermit_secret_spike"

    key_pem = subprocess.check_output(
        ["openssl", "genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048"],
        stderr=subprocess.DEVNULL,
    ).decode("ascii")
    payload = json.dumps(
        {
            "DATABASE_URL": "postgres://notes_app:app-secret-9c41@pg.test:5432/notes?sslmode=verify-full",
            "DATABASE_OWNER_URL": "postgres://notes_owner:owner-secret-7b31@pg.test:5432/notes?sslmode=verify-full",
            "DATABASE_CLIENT_KEY": key_pem,
            "API_KEY": "api-secret-3e91-never-on-cmdline",
        }
    ).encode("utf-8")
    needles = [
        "app-secret-9c41",
        "owner-secret-7b31",
        "api-secret-3e91",
        "BEGIN PRIVATE KEY",
        key_pem.splitlines()[1],
    ]

    fetch_times, total_times = [], []
    for i in range(1, args.runs + 1):
        fetch_ms, total_ms, line = run_cmd_bridge_trial(loader, guest, payload, needles)
        fetch_times.append(fetch_ms)
        total_times.append(total_ms)
        print(f"run {i}: total_ms={total_ms:.2f} | {line}")

    print(
        f"SUMMARY ({args.runs} QEMU/TCG runs, {len(payload)} B JSON w/ RSA-2048 key): "
        f"fetch_ms median={statistics.median(fetch_times):.2f} max={max(fetch_times):.2f} | "
        f"total_ms median={statistics.median(total_times):.2f} max={max(total_times):.2f}"
    )

    if args.check_chardev_hang:
        check_chardev_hang(loader, guest, payload)


if __name__ == "__main__":
    main()
