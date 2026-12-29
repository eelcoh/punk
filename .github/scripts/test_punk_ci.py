"""Tests for .github/workflows/punk.yml macOS path filters, job plan, and ci-ok gate.

Run with `python3 -I -m unittest discover -s .github/scripts -p 'test_*.py'`.
Nothing goes over the external network; the GitHub API is stubbed on 127.0.0.1.
"""

from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
import re
import subprocess
import sys
import tempfile
import textwrap
import threading
import unittest


REPO_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
PUNK_YML = os.path.join(REPO_ROOT, ".github", "workflows", "punk.yml")
RELEASE_YML = os.path.join(REPO_ROOT, ".github", "workflows", "release.yml")


def read_text(path):
    with open(path, encoding="utf-8") as fh:
        return fh.read()


def extract_block(text, anchor_pattern):
    """Extract an indented YAML literal block (`|`) following `anchor_pattern`."""
    m = re.search(anchor_pattern, text, re.MULTILINE)
    if not m:
        raise AssertionError(f"anchor not found: {anchor_pattern}")
    lines = text[m.end():].splitlines()
    block = []
    block_indent = None
    for line in lines:
        if not line.strip():
            block.append("")
            continue
        indent = len(line) - len(line.lstrip(" "))
        if block_indent is None:
            block_indent = indent
        if indent < block_indent:
            break
        block.append(line[block_indent:])
    return "\n".join(block).strip("\n") + "\n"


def extract_filter_patterns(text, filter_name):
    filters_block = extract_block(text, r"^\s*filters:\s*\|\s*$")
    lines = filters_block.splitlines()
    patterns = []
    in_section = False
    for line in lines:
        if re.match(rf"^{re.escape(filter_name)}:\s*$", line):
            in_section = True
            continue
        if in_section:
            if line and not line.startswith(" "):
                break
            m = re.match(r"^\s*-\s*'([^']+)'\s*$", line)
            if m:
                patterns.append(m.group(1))
    if not patterns:
        raise AssertionError(f"no patterns found for filter {filter_name}")
    return patterns


def glob_to_regex(pattern):
    """Match picomatch/minimatch style `**` and `*` globs used by dorny/paths-filter."""
    out = ["^"]
    i = 0
    n = len(pattern)
    while i < n:
        if pattern[i:i + 3] == "**/":
            out.append("(?:.+/)?")
            i += 3
        elif pattern[i:i + 2] == "**":
            out.append(".*")
            i += 2
        elif pattern[i] == "*":
            out.append("[^/]*")
            i += 1
        else:
            out.append(re.escape(pattern[i]))
            i += 1
    out.append("$")
    return re.compile("".join(out))


def matches_any(patterns, path):
    return any(glob_to_regex(p).match(path) for p in patterns)


def run_plan(env_overrides):
    text = read_text(PUNK_YML)
    script = extract_block(text, r"name:\s*Plan jobs[\s\S]*?^\s*run:\s*\|\s*$")
    env = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "EVENT_NAME": "pull_request",
        "SCHEDULE": "",
        "F_RELEASE_LINUX": "false",
        "F_CI": "false",
        "F_COMPILER": "false",
        "F_GOLDEN": "false",
        "F_HOSTS": "false",
        "F_AMBIT": "false",
        "F_EXAMPLES": "false",
        "F_NEW": "false",
        "F_HERMIT": "false",
        "F_PREBUILT_SERVER": "false",
        "F_PREBUILT_MACOS": "false",
        "F_CONTAINER": "false",
        "F_MEMCHECK": "false",
    }
    env.update(env_overrides)
    with tempfile.NamedTemporaryFile("w+", encoding="utf-8", delete=False) as tf:
        out_path = tf.name
    try:
        env["GITHUB_OUTPUT"] = out_path
        proc = subprocess.run(
            ["/bin/bash", "-euo", "pipefail", "-c", script],
            env=env,
            capture_output=True,
            text=True,
            check=True,
        )
        outputs = {}
        for line in read_text(out_path).splitlines():
            if "=" in line:
                k, v = line.split("=", 1)
                outputs[k] = v
        return outputs, proc.stdout
    finally:
        os.unlink(out_path)


def extract_ci_ok_python():
    text = read_text(PUNK_YML)
    run_block = extract_block(text, r"name:\s*Check job results[\s\S]*?^\s*run:\s*\|\s*$")
    m = re.search(r"python3\s*-\s*<<'PY'\n([\s\S]*?)\nPY\s*$", run_block)
    if not m:
        raise AssertionError("python heredoc not found in ci-ok")
    return textwrap.dedent(m.group(1))


class StubApi:
    """Minimal local HTTP server stubbing the GitHub Actions jobs endpoint."""

    def __init__(self, status=200, payload=None):
        self.status = status
        self.payload = payload if payload is not None else {"jobs": []}
        self.paths = []
        parent = self

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                parent.paths.append(self.path)
                body = json.dumps(parent.payload).encode("utf-8")
                self.send_response(parent.status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, fmt, *args):
                pass

        self.server = HTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)

    def __enter__(self):
        self.thread.start()
        host, port = self.server.server_address
        self.url = f"http://{host}:{port}"
        return self

    def __exit__(self, *exc):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=5)


def run_ci_ok(event_name, needs, api_url="", token="test-token"):
    script = extract_ci_ok_python()
    env = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "EVENT_NAME": event_name,
        "NEEDS_JSON": json.dumps(needs),
        "GITHUB_REPOSITORY": "eelcoh/punk",
        "GITHUB_RUN_ID": "12345",
        "GITHUB_RUN_ATTEMPT": "2",
        "GITHUB_API_URL": api_url,
        "GH_TOKEN": token,
    }
    return subprocess.run(
        [sys.executable, "-I", "-c", script],
        env=env,
        capture_output=True,
        text=True,
    )


class PunkCiTests(unittest.TestCase):
    def test_prebuilt_macos_path_filter(self):
        patterns = extract_filter_patterns(read_text(PUNK_YML), "prebuilt-macos")
        should_match = [
            "bench/server-host/macos.sh",
            "bench/server-host/prepare.py",
            "tools/new/prebuilt-server.sh",
            "tools/new/build.rs",
            "tools/new/server/http/src/native.rs",
            "tools/new/server/server/Cargo.toml.in",
            "platforms/server/main.roc",
            "platforms/server/host/Cargo.lock",
            "platforms/server/host/rust-toolchain.toml",
            "test/fixtures/postgres-smoke/src/Main.punk",
        ]
        should_not_match = [
            "README.md",
            "AGENTS.md",
            "docs/adr/0035-no-type-classes.md",
            ".github/workflows/punk.yml",
            ".github/actions/setup-zig/action.yml",
            "test/ci.sh",
            "test/constraints.sh",
            "src/punk/translate.zig",
            "src/punk/project_cli.zig",
            "tools/release/punk.sh",
            "tools/new/server/Dockerfile",
            "tools/new/server/unikernel.sh",
            "tools/new/server/mongo/src/main.rs",
            "bench/server-host/linux-gnu.sh",
            "bench/server-host/postgres-smoke.sh",
            "platforms/server/http/src/hermit_deadline.rs",
        ]
        for path in should_match:
            self.assertTrue(matches_any(patterns, path), f"expected match: {path}")
        for path in should_not_match:
            self.assertFalse(matches_any(patterns, path), f"unexpected match: {path}")

    def test_plan_pull_request_matrix(self):
        docs_out, _ = run_plan({"EVENT_NAME": "pull_request"})
        self.assertEqual(docs_out["prebuilt-macos"], "false")
        self.assertEqual(docs_out["build"], "false")

        ci_out, _ = run_plan({"EVENT_NAME": "pull_request", "F_CI": "true"})
        self.assertEqual(ci_out["compiler"], "true")
        self.assertEqual(ci_out["prebuilt-server"], "true")
        self.assertEqual(ci_out["prebuilt-macos"], "false")

        linux_out, _ = run_plan({"EVENT_NAME": "pull_request", "F_COMPILER": "true"})
        self.assertEqual(linux_out["compiler"], "true")
        self.assertEqual(linux_out["prebuilt-macos"], "false")

        macos_out, _ = run_plan({"EVENT_NAME": "pull_request", "F_PREBUILT_MACOS": "true"})
        self.assertEqual(macos_out["prebuilt-macos"], "true")

    def test_plan_main_and_schedules(self):
        main_out, _ = run_plan({"EVENT_NAME": "push"})
        self.assertEqual(main_out["compiler"], "true")
        self.assertEqual(main_out["prebuilt-macos"], "true")
        self.assertEqual(main_out["release-linux"], "false")

        nightly_out, _ = run_plan({"EVENT_NAME": "schedule", "SCHEDULE": "11 4 * * *"})
        self.assertEqual(nightly_out["prebuilt-macos"], "true")
        for key, value in nightly_out.items():
            if key != "prebuilt-macos":
                self.assertEqual(value, "false", f"nightly should skip {key}")

        bimonthly_out, _ = run_plan({"EVENT_NAME": "schedule", "SCHEDULE": "23 5 1,15 * *"})
        self.assertEqual(bimonthly_out["compiler"], "true")
        self.assertEqual(bimonthly_out["prebuilt-macos"], "true")
        self.assertEqual(bimonthly_out["release-linux"], "true")

        manual_out, _ = run_plan({"EVENT_NAME": "workflow_dispatch"})
        self.assertEqual(manual_out["compiler"], "true")
        self.assertEqual(manual_out["prebuilt-macos"], "true")
        self.assertEqual(manual_out["release-linux"], "true")

    def test_ci_ok_macos_rules(self):
        base = {
            "changes": {"result": "success"},
            "build": {"result": "success"},
            "compiler": {"result": "success"},
            "prebuilt-macos": {"result": "skipped"},
        }
        self.assertEqual(run_ci_ok("pull_request", base).returncode, 0)

        # A job that never had a runner is "abandoned" in `needs` (#596), or "cancelled".
        for result in ("cancelled", "abandoned"):
            with self.subTest(result=result):
                self.check_macos_without_runner(base, result)

        # PR: prebuilt-macos failed -> blocked without even calling the API.
        failed = dict(base, **{"prebuilt-macos": {"result": "failure"}})
        with StubApi(payload={"jobs": [{"name": "prebuilt-macos", "steps": []}]}) as api:
            proc = run_ci_ok("pull_request", failed, api_url=api.url)
            self.assertNotEqual(proc.returncode, 0)
            self.assertEqual(api.paths, [])

    def check_macos_without_runner(self, base, result):
        no_runner = dict(base, **{"prebuilt-macos": {"result": result}})

        # PR: 0 steps (no Mac runner free) -> allowed.
        with StubApi(payload={"jobs": [{"name": "prebuilt-macos", "steps": []}]}) as api:
            proc = run_ci_ok("pull_request", no_runner, api_url=api.url)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn(f"prebuilt-macos: {result} (no macOS runner acquired", proc.stdout)
            self.assertEqual(
                api.paths,
                ["/repos/eelcoh/punk/actions/runs/12345/attempts/2/jobs?per_page=100"],
            )

        # PR: it had a runner (e.g. timeout) -> blocked.
        with StubApi(payload={"jobs": [{"name": "prebuilt-macos", "steps": [{"name": "Set up job"}]}]}) as api:
            proc = run_ci_ok("pull_request", no_runner, api_url=api.url)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn(f"prebuilt-macos={result}", proc.stderr)

        # PR: no Mac runner free, but another job failed or never ran -> blocked.
        for other in ("failure", result):
            other_red = dict(no_runner, compiler={"result": other})
            with StubApi(payload={"jobs": [{"name": "prebuilt-macos", "steps": []}]}) as api:
                proc = run_ci_ok("pull_request", other_red, api_url=api.url)
                self.assertNotEqual(proc.returncode, 0)
                self.assertIn(f"compiler={other}", proc.stderr)

        # PR: API error fails closed.
        with StubApi(status=500, payload={"message": "boom"}) as api:
            proc = run_ci_ok("pull_request", no_runner, api_url=api.url)
            self.assertNotEqual(proc.returncode, 0)

        # main and schedule: always fails ci-ok.
        for event in ("push", "schedule", "workflow_dispatch"):
            with StubApi(payload={"jobs": [{"name": "prebuilt-macos", "steps": []}]}) as api:
                proc = run_ci_ok(event, no_runner, api_url=api.url)
                self.assertNotEqual(proc.returncode, 0, f"{event} should fail")
                self.assertEqual(api.paths, [])

    def test_workflow_invariants(self):
        punk = read_text(PUNK_YML)
        ci_patterns = extract_filter_patterns(punk, "ci")
        self.assertTrue(matches_any(ci_patterns, ".github/scripts/test_punk_ci.py"))
        self.assertTrue(matches_any(ci_patterns, ".github/workflows/punk.yml"))
        self.assertIn("python3 -I -m unittest discover -s .github/scripts -p 'test_*.py'", punk)
        self.assertIn("if: needs.changes.outputs.prebuilt-macos == 'true'", punk)
        self.assertIn(
            "if: github.event_name == 'workflow_dispatch' || (github.event_name == 'schedule' && github.event.schedule == '23 5 1,15 * *')",
            punk,
        )
        self.assertIn("cancel-in-progress: ${{ github.event_name == 'pull_request' }}", punk)

        release = read_text(RELEASE_YML)
        self.assertIn('"macos-15"', release)


if __name__ == "__main__":
    unittest.main()
