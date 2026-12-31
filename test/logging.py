#!/usr/bin/env python3
"""Generated native hosts: JSON/plain stdout, secret redaction, and feature parity."""
import datetime
import http.client
import json
import os
import pathlib
import signal
import socket
import subprocess
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent
PUNK = ROOT / "zig-out/bin/punk"
SECRET = "logging-private-key-never-print"
SOURCE = '''module Main exposing (Settings, main)

import Platform.Config as Config
import Platform.Http as Http exposing [Request, Response]
import Platform.Log as Log
import Platform.Secret as Secret exposing [Secret]


type alias Settings =
    { key : Secret }


main =
    { settings = Config.map (fn key = { key }) (Config.secret "API_KEY"), handle! = handle! }


handle! : Settings -> Request => Response
handle! settings _ =
    Log.info! (Str.inspect settings.key)
    Log.warn! "line one\\nline two"
    Log.error! "failure with \\"quotes\\" and \\\\ slash"
    Http.json 200 "{}"
'''


def command(args, cwd):
    subprocess.run([str(x) for x in args], cwd=cwd, check=True)


def request(port, path):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=1)
    try:
        connection.request("GET", path)
        response = connection.getresponse()
        response.read()
        return response.status
    finally:
        connection.close()


def serve(binary, work, env, mode):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    out = work / "stdout.log"
    err = work / "stderr.log"
    with out.open("wb") as stdout, err.open("wb") as stderr:
        process = subprocess.Popen([str(binary)], env={**env, "HOST": "127.0.0.1", "PORT": str(port)}, stdout=stdout, stderr=stderr)
        try:
            deadline = time.monotonic() + 15
            while True:
                assert process.poll() is None, err.read_text() + out.read_text()
                try:
                    if request(port, "/readyz") == 200:
                        break
                except (OSError, http.client.HTTPException):
                    pass
                assert time.monotonic() < deadline, "host failed to become ready"
                time.sleep(0.05)
            assert request(port, "/logs") == 200
            process.send_signal(signal.SIGTERM)
            assert process.wait(timeout=12) == 0, err.read_text()
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
    output = out.read_text()
    assert SECRET not in output + err.read_text()
    assert "\x1b" not in output, "redirected stdout contains ANSI"
    if mode == "json":
        lines = [json.loads(line) for line in output.splitlines()]
        assert lines, "startup produced no logs"
        for line in lines:
            assert line["severity"] in {"DEBUG", "INFO", "WARNING", "ERROR"}
            assert isinstance(line["message"], str)
            datetime.datetime.fromisoformat(line["time"].replace("Z", "+00:00"))
            assert "logging.googleapis.com/trace" not in line, "no endpoint must create no IDs"
        messages = [line["message"] for line in lines]
        assert any("listens on" in message for message in messages)
        assert any("<secret>" in message for message in messages)
        assert {line["severity"] for line in lines} >= {"INFO", "WARNING", "ERROR"}
        assert sum("line one" in message and "line two" in message for message in messages) == 1
    else:
        assert "<secret>" in output and "INFO" in output
        assert "WARN" in output and "ERROR" in output
        assert sum("line one" in line and "line two" in line for line in output.splitlines()) == 1


def run():
    env = {key: value for key, value in os.environ.items() if not key.startswith("OTEL_") and key not in {"LOG_FORMAT", "NO_COLOR"}}
    env["API_KEY"] = SECRET
    with tempfile.TemporaryDirectory(prefix="punk-logging-") as temporary:
        work = pathlib.Path(temporary)
        app = work / "app"
        command([PUNK, "new", "server", "logging-check", app], ROOT)
        (app / "src/Main.punk").write_text(SOURCE)
        lib = app / ".punk/host/src/lib.rs"
        lib.write_text(lib.read_text().replace('pub const SETTINGS: &[&str] = &[];', 'pub const SETTINGS: &[&str] = &["API_KEY"];'))
        command([PUNK, "fmt", "src/Main.punk"], app)
        command([PUNK, "check", "--schema", "src/Main.punk"], app)
        command([PUNK, "check", "--json", "src/Main.punk"], app)
        for otel in [False, True]:
            if otel:
                manifest = app / "punk.toml"
                manifest.write_text(manifest.read_text() + "\n[telemetry]\notlp = true\n")
                command([PUNK, "check", "--schema", "src/Main.punk"], app)
            command([PUNK, "build"], app)
            binary = app / "build/logging-check"
            serve(binary, work, env, "plain")
            serve(binary, work, {**env, "LOG_FORMAT": "json"}, "json")
            invalid = subprocess.run([str(binary)], env={**env, "LOG_FORMAT": SECRET}, capture_output=True, timeout=10)
            assert invalid.returncode != 0
            assert b"LOG_FORMAT must be plain or json" in invalid.stderr
            assert SECRET.encode() not in invalid.stdout + invalid.stderr
        print("logging.py: generated default/OTel hosts preserve JSON/plain logging and redaction")


if __name__ == "__main__":
    run()
