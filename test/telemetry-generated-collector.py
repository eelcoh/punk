#!/usr/bin/env python3
"""Send generated native/Hermit request/query telemetry to the pinned Collector."""
import calendar
import contextlib
import datetime
import http.client
import json
import os
import pathlib
import re
import shlex
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.parse
import uuid

ROOT = pathlib.Path(__file__).resolve().parents[1]
PUNK = ROOT / "zig-out/bin/punk"
REMOTE_TRACE, REMOTE_SPAN = "ab" * 16, "cd" * 8
PRIVATE = ["private-value", "private-query", "private-auth", "private-cookie", "private-baggage", "private-state"]


def command(args, cwd=ROOT, **kwargs):
    return subprocess.run([str(value) for value in args], cwd=cwd, check=True, **kwargs)


def port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def request(listen, path, method="GET", body=None):
    connection = http.client.HTTPConnection("127.0.0.1", listen, timeout=3)
    try:
        connection.request(method, path, body=body, headers={
            "content-type": "application/json", "authorization": "private-auth",
            "cookie": "private-cookie", "baggage": "private-baggage", "tracestate": "private-state",
            "traceparent": f"00-{REMOTE_TRACE}-{REMOTE_SPAN}-01",
        })
        response = connection.getresponse()
        return response.status, response.read()
    finally:
        connection.close()


def collector_logs(engine, container):
    result = command([engine, "logs", container], capture_output=True, text=True, timeout=5)
    return result.stdout + result.stderr


def resource_blocks(logs, kind, service):
    markers = list(re.finditer(r"(?m)^[^\n]*(ResourceSpans|ResourceMetrics) #\d+[ \t]*$", logs))
    blocks = []
    for index, marker in enumerate(markers):
        end = markers[index + 1].start() if index + 1 < len(markers) else len(logs)
        block = logs[marker.end():end]
        if marker.group(1) == kind and re.search(r"service\.name: Str\(" + re.escape(service) + r"\)", block):
            blocks.append(block)
    return blocks


def nanos(value):
    match = re.match(r"(\d{4}-\d\d-\d\d)[ T](\d\d:\d\d:\d\d)(?:\.(\d{1,9}))?", value)
    assert match, "Collector timestamp was not decoded"
    seconds = calendar.timegm(datetime.datetime.strptime(" ".join(match.group(1, 2)), "%Y-%m-%d %H:%M:%S").timetuple())
    return seconds * 10**9 + int((match.group(3) or "").ljust(9, "0"))


def spans_for(logs, service):
    spans = []
    for resource in resource_blocks(logs, "ResourceSpans", service):
        for block in re.split(r"(?m)^Span #\d+\s*$", resource)[1:]:
            header = block.split("Attributes:", 1)[0]
            fields = dict(re.findall(r"(?m)^[ \t]*(Trace ID|Parent ID|ID|Name|Kind|Start time|End time|Status code)[ \t]*:[ \t]*([^\r\n]*)$", header))
            fields = {key: value.strip() for key, value in fields.items()}
            attrs = dict(re.findall(r"-> ([\w.]+): (?:Str|Int)\(([^\n]*)\)", block))
            spans.append((fields, attrs))
    return spans


def validate(logs, service, mode, app_logs, forbidden):
    spans = spans_for(logs, service)
    roots = {fields["ID"]: (fields, attrs) for fields, attrs in spans if fields.get("Name") == "HTTP request"}
    queries = [(fields, attrs) for fields, attrs in spans if fields.get("Name") == "database query"]
    assert len(roots) == len(queries) == 4, "Collector must decode one query child per app request and no probes/startup spans"
    assert len({fields["ID"] for fields, _ in spans}) == 8
    for fields, attrs in queries:
        parent, _ = roots[fields["Parent ID"]]
        assert fields["Trace ID"] == parent["Trace ID"]
        assert fields["Kind"] == "Client" and parent["Kind"] == "Server"
        assert re.fullmatch("[0-9a-f]{32}", fields["Trace ID"])
        assert re.fullmatch("[0-9a-f]{16}", fields["ID"])
        assert nanos(parent["Start time"]) <= nanos(fields["Start time"]) <= nanos(fields["End time"]) <= nanos(parent["End time"])
        assert nanos(fields["Start time"]) > 2**53, "real nanoseconds must retain 64-bit precision"
        assert fields["Status code"] == ("Error" if "error.type" in attrs else "Unset")
        assert attrs["db.system"] == "postgresql"
        assert attrs["db.operation.name"] in ("select", "insert")
        assert re.fullmatch("[0-9a-f]{16}", attrs["punk.query.id"])
        assert parent["Trace ID"] in app_logs and parent["ID"] in app_logs
    assert len({attrs["punk.query.id"] for _, attrs in queries}) == 3
    assert sum(attrs.get("error.type") == "database" for _, attrs in queries) == 1
    assert sum(attrs.get("http.response.status_code") == "503" for _, attrs in roots.values()) == 1
    assert sum(attrs.get("http.response.status_code") == "201" for _, attrs in roots.values()) == 1
    for fields, attrs in roots.values():
        assert fields["Status code"] == ("Error" if attrs["http.response.status_code"] == "503" else "Unset")
        if mode == "continue":
            assert fields["Trace ID"] == REMOTE_TRACE and fields["Parent ID"] == REMOTE_SPAN
        else:
            assert fields["Trace ID"] != REMOTE_TRACE
            assert not fields["Parent ID"].strip("0")
    if mode == "link":
        resources = "".join(resource_blocks(logs, "ResourceSpans", service))
        assert resources.count(REMOTE_TRACE) == resources.count(REMOTE_SPAN) == 4
    metrics = resource_blocks(logs, "ResourceMetrics", service)
    assert metrics, "generated server did not export real metrics"
    decoded = {block.split("\n", 1)[0].strip(): block for block in metrics[-1].split("Name: ")[1:]}
    for name, count in [("punk.http.requests", 4), ("punk.http.errors", 1)]:
        values = re.findall(r"(?m)^[ \t]*Value: (\d+)[ \t]*$", decoded[name])
        assert sum(map(int, values)) == count, "decoded RED counter must exclude probes"
    assert sum(map(int, re.findall(r"(?m)^Count: (\d+)[ \t]*$", decoded["punk.http.duration_ms"]))) == 4
    assert "UNMATCHED" in decoded["punk.http.requests"]
    assert "AggregationTemporality: Cumulative" in decoded["punk.http.requests"]
    pool = decoded["punk.db.pool_wait_ms"]
    assert re.findall(r"-> db.system: Str\(([^)]+)\)", pool) == ["postgresql", "mongodb"]
    pool_attributes = re.findall(r"Data point attributes:\n((?:[ \t]+-> [^\n]+\n)+)", pool)
    assert len(pool_attributes) == 2
    assert all(re.findall(r"-> ([\w.]+):", attributes) == ["db.system"] for attributes in pool_attributes)
    checkouts = list(map(int, re.findall(r"(?m)^Count: (\d+)[ \t]*$", pool)))
    assert len(checkouts) == 2 and checkouts[0] > 0 and checkouts[1] == 0, "real pool checkouts must survive Collector decoding"
    for value in [*PRIVATE, *forbidden, "SELECT ", "INSERT INTO ", "/items", "baggage", "tracestate"]:
        assert value not in logs and value not in app_logs, "private input reached Collector or host logs"


class Fixture:
    def __init__(self, base_url, app, sql):
        self.sql = sql
        self.name = "punk_otel_" + uuid.uuid4().hex[:16]
        self.password = uuid.uuid4().hex
        self.owner_name = self.name + "_owner"
        self.owner_password = uuid.uuid4().hex
        parsed = urllib.parse.urlsplit(base_url)
        owner_authority = f"{self.owner_name}:{self.owner_password}@{parsed.hostname or '127.0.0.1'}:{parsed.port or 5432}"
        self.owner = urllib.parse.urlunsplit(parsed._replace(netloc=owner_authority, path="/" + self.name))
        authority = f"{self.name}:{self.password}@{parsed.hostname or '127.0.0.1'}:{parsed.port or 5432}"
        self.url = urllib.parse.urlunsplit(parsed._replace(netloc=authority, path="/" + self.name))
        self.app = app
        self.token = "collector-auth-" + uuid.uuid4().hex

    @contextlib.contextmanager
    def provision(self):
        try:
            self.sql(f"CREATE ROLE {self.name} LOGIN PASSWORD '{self.password}'")
            self.sql(f"CREATE ROLE {self.owner_name} LOGIN PASSWORD '{self.owner_password}'")
            self.sql(f"CREATE DATABASE {self.name} OWNER {self.owner_name}")
            command([PUNK, "new", "server", "--db", "postgres", "telemetry-collector-app", self.app])
            fixture = ROOT / "test/fixtures/postgres-smoke"
            manifest = (fixture / "punk.toml").read_text().replace('name = "pg-smoke"', 'name = "telemetry-collector-app"')
            (self.app / "punk.toml").write_text(manifest + "\n[telemetry]\notlp = true\n")
            source = (fixture / "src/Main.punk").read_text().replace('Log.info! "${req.method} ${req.path}"', 'Log.info! "request"')
            (self.app / "src/Main.punk").write_text(source)
            command([PUNK, "fmt", "src/Main.punk"], self.app)
            command([PUNK, "check", "--schema", "src/Main.punk"], self.app)
            command([PUNK, "check", "--json", "src/Main.punk"], self.app)
            yield
        finally:
            self.sql(f"DROP DATABASE IF EXISTS {self.name} WITH (FORCE)")
            self.sql(f"DROP ROLE IF EXISTS {self.name}")
            self.sql(f"DROP ROLE IF EXISTS {self.owner_name}")

    def exercise(self, listen, process):
        until = time.monotonic() + 60
        while time.monotonic() < until:
            assert process.poll() is None, f"generated server exited before readiness (exit {process.returncode})"
            try:
                if request(listen, "/readyz")[0] == 200:
                    break
            except OSError:
                pass
            time.sleep(0.05)
        else:
            raise AssertionError("generated server did not become ready")
        assert request(listen, "/livez")[0] == 200
        status, body = request(listen, "/items?token=private-query", "POST", json.dumps({"name": "private-value"}))
        assert status == 201
        item = json.loads(body)["id"]
        assert request(listen, "/items")[0] == 200
        status, body = request(listen, "/items/" + item)
        assert status == 200 and json.loads(body)["name"] == "private-value"
        command(["psql", "-XqAt", self.owner, "-v", "ON_ERROR_STOP=1", "-c", f"REVOKE SELECT ON items FROM {self.name}"], stdout=subprocess.DEVNULL)
        try:
            assert request(listen, "/items")[0] == 503
        finally:
            command(["psql", "-XqAt", self.owner, "-v", "ON_ERROR_STOP=1", "-c", f"GRANT SELECT ON items TO {self.name}"], stdout=subprocess.DEVNULL)
        return item

    def settings(self, endpoint, service, mode):
        return {"OTEL_EXPORTER_OTLP_ENDPOINT": endpoint, "OTEL_SERVICE_NAME": service,
                "OTEL_ALLOW_PRIVATE_ENDPOINT": "true", "OTEL_TRACEPARENT_MODE": mode,
                "OTEL_EXPORTER_OTLP_HEADERS": f"x-collector-token={self.token}",
                "DATABASE_OWNER_URL": self.owner, "DATABASE_URL": self.url}

    def native(self, endpoint, service, mode, work):
        listen = port()
        base = {key: value for key, value in os.environ.items() if not key.startswith("OTEL_")}
        with (work / "server.log").open("wb") as log:
            process = subprocess.Popen([str(self.app / "build/telemetry-collector-app")], env={**base, **self.settings(endpoint, service, mode), "HOST": "127.0.0.1", "PORT": str(listen)}, stdout=log, stderr=log)
            try:
                item = self.exercise(listen, process)
                process.send_signal(signal.SIGTERM)
                assert process.wait(timeout=5) == 0
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait()
        return (work / "server.log").read_text(), item

    def hermit(self, address, service, mode, work):
        loader = str(pathlib.Path(os.environ["HERMIT_LOADER"]).resolve())
        secrets = str(pathlib.Path(os.environ["PUNK_SECRETS"]).resolve())
        target = pathlib.Path(os.environ["CARGO_TARGET_DIR"])
        binary = target / "x86_64-unknown-hermit/release/telemetry-collector-app"
        settings = self.settings("http://10.0.2.2:" + address.rsplit(":", 1)[1], service, mode)
        for key in ("DATABASE_OWNER_URL", "DATABASE_URL"):
            parsed = urllib.parse.urlsplit(settings[key])
            assert parsed.hostname in ("localhost", "127.0.0.1"), "Hermit acceptance needs the local Postgres service"
            # The isolated loopback Postgres service is reached through QEMU's
            # private host gateway. Preserve an explicit TLS mode; otherwise use
            # the same plaintext test connection as on native loopback.
            query = urllib.parse.parse_qsl(parsed.query, keep_blank_values=True)
            if not any(name == "sslmode" for name, _ in query):
                query.append(("sslmode", "disable"))
            settings[key] = urllib.parse.urlunsplit(parsed._replace(
                netloc=parsed.netloc.replace(parsed.hostname, "10.0.2.2", 1),
                query=urllib.parse.urlencode(query),
            ))
        sock, ready = work / "secret.sock", work / "ready"
        ready.unlink(missing_ok=True)
        with (work / "helper.log").open("wb") as log:
            helper = subprocess.Popen([secrets, "serve", "--ready-file", str(ready), str(sock)], stdin=subprocess.PIPE, stdout=log, stderr=log)
            guest = None
            try:
                helper.stdin.write(b"".join(f"{key}={value}\0".encode() for key, value in settings.items()))
                helper.stdin.close()
                until = time.monotonic() + 5
                while not ready.exists() and time.monotonic() < until:
                    assert helper.poll() is None, "secret helper exited"
                    time.sleep(0.02)
                assert ready.exists(), "secret helper never became ready"
                bridge = work / "bridge"
                bridge.write_text(f"#!/bin/sh\nexec {shlex.quote(secrets)} bridge {shlex.quote(str(sock))}\n")
                bridge.chmod(0o700)
                listen = port()
                args = ["qemu-system-x86_64"]
                if os.access("/dev/kvm", os.R_OK | os.W_OK):
                    args += ["-enable-kvm"]
                args += ["-cpu", "qemu64,apic,fsgsbase,fxsr,rdrand,rdseed,rdtscp,xsave,xsaveopt", "-smp", "1", "-m", "256M", "-display", "none", "-serial", "stdio", "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04", "-kernel", loader, "-initrd", str(binary), "-append", "env=PORT=8080 env=PUNK_SECRETS_URL=http://10.0.2.100/secrets", "-netdev", f"user,id=net0,hostfwd=tcp:127.0.0.1:{listen}-:8080,guestfwd=tcp:10.0.2.100:80-cmd:{shlex.quote(str(bridge))}", "-device", "virtio-net-pci,netdev=net0,disable-legacy=on"]
                assert all(value not in " ".join(args) for value in settings.values())
                with (work / "server.log").open("wb") as serial:
                    guest = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=serial, stderr=serial)
                    item = self.exercise(listen, guest)
                    started = time.monotonic()
                    guest.communicate(input=b"punk-microvm: shutdown\n", timeout=6)
                    assert guest.returncode == 3 and time.monotonic() - started < 5
                assert not sock.exists(), "one-shot secret channel was not revoked"
            finally:
                if guest is not None and guest.poll() is None:
                    guest.kill()
                    guest.wait()
                if helper.poll() is None:
                    helper.terminate()
                helper.wait(timeout=3)
        return (work / "server.log").read_text(errors="replace"), item


def main():
    engine, container, address = sys.argv[1:]
    assert re.fullmatch(r"127\.0\.0\.1:[0-9]+", address), "Collector must be isolated on loopback"
    base_url = os.environ.get("PUNK_TEST_POSTGRES")
    if not base_url:
        assert os.environ.get("PUNK_REQUIRE_POSTGRES") != "1", "PUNK_TEST_POSTGRES is required"
        print("telemetry-generated-collector: skipped (set PUNK_TEST_POSTGRES)")
        return
    assert PUNK.is_file(), "build zig-out/bin/punk before generated Collector acceptance"
    def sql(text):
        command(["psql", "-XqAt", base_url, "-v", "ON_ERROR_STOP=1", "-c", text], stdout=subprocess.DEVNULL)
    with tempfile.TemporaryDirectory(prefix="punk-generated-collector-") as temporary:
        work = pathlib.Path(temporary)
        fixture = Fixture(base_url, work / "app", sql)
        with fixture.provision():
            command([PUNK, "build"], fixture.app)
            targets = ["native"]
            if os.environ.get("HERMIT_LOADER"):
                assert os.environ.get("PUNK_SECRETS"), "Hermit acceptance requires PUNK_SECRETS"
                features = command([PUNK, "host-features"], fixture.app, capture_output=True, text=True).stdout.strip()
                assert features == "otel"
                app_name = command([PUNK, "host-name"], fixture.app, capture_output=True, text=True).stdout.strip()
                env = {**os.environ, "PUNK": str(PUNK), "PUNK_APP_NAME": app_name, "HERMIT_LOG_LEVEL_FILTER": "Warn"}
                command(["cargo", "build", "--locked", "--release", "--target", "x86_64-unknown-hermit", "--features", features], fixture.app / ".punk/host", env=env)
                targets.append("hermit")
            for target in targets:
                for mode in ("link", "continue"):
                    service = f"punk-generated-{target}-{mode}-" + uuid.uuid4().hex
                    try:
                        logs, item = fixture.native("http://" + address, service, mode, work) if target == "native" else fixture.hermit(address, service, mode, work)
                    except BaseException:
                        path = work / "server.log"
                        tail = path.read_text(errors="replace")[-8000:] if path.exists() else "server log unavailable"
                        for value in [*PRIVATE, fixture.url, fixture.owner, fixture.password, fixture.owner_password, fixture.token]:
                            tail = tail.replace(value, "[redacted]")
                        print(f"telemetry-generated-collector: {target}/{mode} failed:\n{tail}", file=sys.stderr)
                        raise
                    for attempt in range(100):
                        decoded = collector_logs(engine, container)
                        if len(spans_for(decoded, service)) == 8 and resource_blocks(decoded, "ResourceMetrics", service):
                            break
                        time.sleep(0.1)
                    else:
                        raise AssertionError("official Collector did not decode all generated spans/metrics")
                    forbidden = [fixture.password, fixture.token, item]
                    owner_password = urllib.parse.urlsplit(fixture.owner).password
                    if owner_password:
                        forbidden.append(owner_password)
                    validate(decoded, service, mode, logs, forbidden)
                    print(f"telemetry-generated-collector: {target}/{mode} real query correlation, RED, pool checkouts, privacy and shutdown passed", flush=True)


if __name__ == "__main__":
    main()
