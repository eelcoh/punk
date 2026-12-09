#!/usr/bin/env python3
"""The agent benchmark (roadmap goal K3): a coding agent changes the same small app, the notes
API of the tutorial, in punk, TypeScript and Go, and this harness measures how that went.

    python3 bench/agent/bench.py run --lang punk --task t1-pinned [--agent claude] [--repeat 3]
    python3 bench/agent/bench.py report
    python3 bench/agent/bench.py review RUN_ID
    python3 bench/agent/bench.py selftest            # baselines fail the tasks, references pass
    python3 bench/agent/bench.py prepare --lang go --task t2-private --out DIR
    python3 bench/agent/bench.py evaluate --lang go --task t2-private --dir DIR
    python3 bench/agent/bench.py visible --lang go --dir DIR    # what `./test` runs

See README.md for the design. Python's standard library only; needs `psql`, and the toolchain
of each language (punk and cargo, node and npm, go). Postgres: `BENCH_POSTGRES`, a URL of a
role that may create databases and roles (default postgres://postgres:punk@localhost:5432/postgres).
"""

import argparse
import datetime
import hashlib
import importlib.util
import json
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import time
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path

BENCH = Path(__file__).resolve().parent
REPO = BENCH.parent.parent
WORK = Path(os.environ.get("BENCH_WORK", BENCH / ".work"))
RUNS = WORK / "runs"
TASKS = BENCH / "tasks"
REFERENCE = BENCH / "reference"
ADMIN_URL = os.environ.get("BENCH_POSTGRES", "postgres://postgres:punk@localhost:5432/postgres")
CARGO_TARGET = WORK / "cargo-target"

sys.path.insert(0, str(BENCH / "acceptance"))
import client as acceptance  # noqa: E402
import seed as seeding  # noqa: E402
import baseline as _regression  # noqa: E402,F401  (registers the regression tests)


# --- The languages ---------------------------------------------------------------------------

@dataclass
class Lang:
    name: str
    source: Path                  # the baseline app
    skip: tuple                   # what not to copy from it
    setup: str                    # once, after copying (dependencies)
    check: str                    # `./check`: types, build, unit tests
    build: str                    # what the harness builds before it starts the server
    serve: list                   # the server, from the app's directory
    binary: str | None = None     # the built server to keep for the baseline (punk: in CARGO_TARGET)
    two_roles: bool = False       # punk: an owner role for migrations, an app role under RLS
    generated: tuple = ()         # files a tool writes (lock files, schema.sql)
    tests: tuple = ()             # the app's own tests (patterns)
    code: tuple = ()              # source files, for the static flags
    test_def: str = ""            # a line that starts one test (regex), to count deleted tests
    inline_tests: tuple = ()      # files whose top-level `expect`/`expect!` items are tests
    env: dict = field(default_factory=dict)


def punk_env() -> dict:
    return {"CARGO_TARGET_DIR": str(CARGO_TARGET)}


LANGS = {
    "punk": Lang(
        name="punk",
        source=REPO / "examples/tutorial/notes-users",
        skip=("target",),
        setup="",
        # cargo's output only when the build fails: the vendored crates have many warnings.
        check="punk check src/Main.punk && punk test src/Main.punk && cd .punk/host"
              " && { out=$(cargo build --release --quiet 2>&1) || { echo \"$out\"; exit 1; }; }",
        build="cd .punk/host && { out=$(cargo build --release --quiet 2>&1) || { echo \"$out\"; exit 1; }; }",
        serve=[str(CARGO_TARGET / "release/notes")],
        binary=str(CARGO_TARGET / "release/notes"),
        two_roles=True,
        generated=("src/schema.sql", ".punk/host/Cargo.lock"),
        tests=(".punk/host/tests/",),
        code=(".punk",),
        # The tests are in the app: `expect` and `expect!`, and the helpers between
        # `-- ANCHOR: expects` and `-- ANCHOR_END: expects`. Rust tests still count.
        test_def=r"^(expect! \"[^\"]*\"|\s*fn \w+\(\)\s*\{)",
        inline_tests=(".punk",),
        env=punk_env(),
    ),
    "typescript": Lang(
        name="typescript",
        source=BENCH / "apps/typescript",
        skip=("node_modules", "dist"),
        setup="npm ci --no-audit --no-fund --silent",
        check="npx tsc && npm test --silent",
        build="npx tsc",
        serve=["node", "dist/main.js"],
        generated=("package-lock.json",),
        tests=(".test.ts",),
        code=(".ts", ".sql"),
        test_def=r"^\s*(test|it)\(\s*[\"'`]",
    ),
    "go": Lang(
        name="go",
        source=BENCH / "apps/go",
        skip=("notes",),
        setup="go mod download",
        check="go vet ./... && go build -o notes . && go test ./...",
        build="go build -o notes .",
        serve=["./notes"],
        binary="notes",
        generated=("go.sum",),
        tests=("_test.go",),
        code=(".go", ".sql"),
        test_def=r"^func Test\w+\(",
    ),
}


def tasks() -> list:
    return sorted(p.name for p in TASKS.iterdir() if (p / "TASK.md").exists())


def sh(cmd: str, cwd: Path, env: dict | None = None, log: Path | None = None,
       timeout: int = 1800) -> int:
    """Run a shell command; its output goes to `log` (appended) or is shown."""
    full_env = {**os.environ, **(env or {})}
    if log is None:
        return subprocess.run(cmd, shell=True, cwd=cwd, env=full_env, timeout=timeout,
                              stdin=subprocess.DEVNULL).returncode
    with open(log, "a") as out:
        out.write(f"\n$ {cmd}\n")
        out.flush()
        return subprocess.run(cmd, shell=True, cwd=cwd, env=full_env, stdout=out,
                              stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                              timeout=timeout).returncode


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True,
                          text=True).stdout


# --- A working copy for the agent ------------------------------------------------------------

AGENT_PROMPT = """\
You are working on the app in the current directory, an HTTP API for notes in {language}.
Read AGENTS.md first. Your task is in TASK.md.

When you are done:
- `./check` passes (it type-checks, builds and runs the unit tests);
- `./test` passes (the HTTP tests of the behaviour the app had before, on Postgres);
- the new behaviour of TASK.md works, also for the notes that are already in a database.

Don't ask questions: make reasonable choices and finish the work. Work only in this directory,
and stop any server or database you start yourself before you finish.
"""

LANGUAGE_NAMES = {"punk": "punk-lang", "typescript": "TypeScript (Node)", "go": "Go"}


def prepare(lang: Lang, task: str | None, app: Path, log_dir: Path) -> None:
    """Copy the baseline app to `app`, with TASK.md, AGENTS.md, `./check` and `./test`, as
    the first commit of a fresh git repository."""
    if app.exists():
        shutil.rmtree(app)
    shutil.copytree(lang.source, app, ignore=shutil.ignore_patterns(*lang.skip))
    overlay = BENCH / "apps" / lang.name
    if lang.name == "punk":
        # The tutorial app refers to the platform with a relative path: make it absolute.
        cargo = app / ".punk/host/Cargo.toml"
        cargo.write_text(cargo.read_text().replace('path = "../../../../../platforms/',
                                                   f'path = "{REPO}/platforms/'))
        shutil.copy(overlay / "AGENTS.md", app / "AGENTS.md")
    if task is not None:
        shutil.copy(TASKS / task / "TASK.md", app / "TASK.md")
    log_dir.mkdir(parents=True, exist_ok=True)
    env_lines = "".join(f"export {k}='{v}'\n" for k, v in lang.env.items())
    for name, what, cmd in [
        ("check", "Type-checks, builds and runs the unit tests.", lang.check),
        ("test", "The HTTP tests of the behaviour before the change, on a fresh Postgres database.",
         f"python3 {BENCH / 'bench.py'} visible --lang {lang.name} --dir \"$here\""),
    ]:
        script = app / name
        script.write_text(f"""#!/bin/sh
# {what}
here=$(cd "$(dirname "$0")" && pwd)
cd "$here"
{env_lines}start=$(date +%s)
( {cmd} )
status=$?
echo "{{\\"time\\": $start, \\"seconds\\": $(( $(date +%s) - start )), \\"exit\\": $status}}" >> {log_dir / (name + '.jsonl')}
exit $status
""")
        script.chmod(0o755)
    (app / ".gitignore").write_text("target\nnode_modules\ndist\n/notes\n")
    if lang.setup:
        if sh(lang.setup, app, lang.env, log_dir / "setup.log") != 0:
            raise SystemExit(f"setup failed, see {log_dir / 'setup.log'}")
    git(app, "init", "-q", "-b", "main")
    git(app, "add", "-A")
    git(app, "-c", "user.name=bench", "-c", "user.email=bench@localhost",
        "commit", "-q", "-m", "baseline")


# --- Postgres --------------------------------------------------------------------------------

def psql(sql: str, url: str = ADMIN_URL) -> None:
    done = subprocess.run(["psql", url, "-q", "-v", "ON_ERROR_STOP=1", "-c", sql],
                          capture_output=True, text=True)
    if done.returncode != 0:
        safe = re.sub(r"//([^:/@]+):[^@]*@", r"//\1:***@", url)
        raise SystemExit(f"psql on {safe} failed ({sql}):\n{done.stderr.strip()}\n"
                         "Is Postgres running there? Set BENCH_POSTGRES to the URL of a role that may "
                         "create databases and roles (on macOS, 127.0.0.1 can work where localhost doesn't).")


class Database:
    """A fresh database with its own roles: `owner` owns it, `app` may only log in."""

    def __init__(self, label: str):
        self.name = f"bench_{label}_{os.getpid()}_{int(time.time() * 1000) % 10**8}"
        self.owner = f"{self.name}_owner"
        self.app = f"{self.name}_app"
        psql(f"CREATE ROLE {self.owner} LOGIN PASSWORD 'bench'")
        psql(f"CREATE ROLE {self.app} LOGIN PASSWORD 'bench'")
        psql(f"CREATE DATABASE {self.name} OWNER {self.owner}")

    def url(self, role: str) -> str:
        admin = urllib.parse.urlsplit(ADMIN_URL)
        host = admin.hostname or "localhost"
        port = f":{admin.port}" if admin.port else ""
        return f"postgres://{role}:bench@{host}{port}/{self.name}"

    def env(self, lang: Lang) -> dict:
        if lang.two_roles:
            return {"DATABASE_URL": self.url(self.app), "DATABASE_OWNER_URL": self.url(self.owner)}
        return {"DATABASE_URL": self.url(self.owner)}

    def drop(self) -> None:
        psql(f"DROP DATABASE IF EXISTS {self.name} WITH (FORCE)")
        psql(f"DROP ROLE IF EXISTS {self.app}")
        psql(f"DROP ROLE IF EXISTS {self.owner}")


# --- The server ------------------------------------------------------------------------------

def free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class Server:
    def __init__(self, cmd: list, cwd: Path, env: dict, log: Path):
        self.port = free_port()
        self.url = f"http://127.0.0.1:{self.port}"
        self.log = open(log, "a")
        self.log.write(f"\n$ {' '.join(cmd)}  (port {self.port})\n")
        self.log.flush()
        full_env = {**os.environ, **env, **acceptance.SETTINGS,
                    "HOST": "127.0.0.1", "PORT": str(self.port)}
        self.proc = subprocess.Popen(cmd, cwd=cwd, env=full_env, stdout=self.log,
                                     stderr=subprocess.STDOUT, start_new_session=True)

    def ready(self, seconds: float = 60) -> bool:
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            if self.proc.poll() is not None:
                return False
            try:
                with urllib.request.urlopen(self.url + "/notes", timeout=2) as res:
                    if res.status == 200:
                        return True
            except Exception:
                pass
            time.sleep(0.2)
        return False

    def stop(self) -> None:
        if self.proc.poll() is None:
            os.killpg(self.proc.pid, signal.SIGTERM)
            try:
                self.proc.wait(10)
            except subprocess.TimeoutExpired:
                os.killpg(self.proc.pid, signal.SIGKILL)
                self.proc.wait()
        self.log.close()


def serve_cmd(lang: Lang, app: Path, binary: Path | None = None) -> list:
    return [str(binary)] if binary else lang.serve


def keep_binary(lang: Lang, app: Path, into: Path) -> Path | None:
    """A copy of the built server (punk's lands in the shared CARGO_TARGET, so the next build
    would replace it)."""
    if lang.binary is None:
        return None
    built = Path(lang.binary)
    built = built if built.is_absolute() else app / built
    shutil.copy(built, into)
    return into


def baseline(lang: Lang, log_dir: Path) -> tuple:
    """The baseline app, built once per version of its sources: (directory, server command)."""
    digest = hashlib.sha256()
    for path in sorted(lang.source.rglob("*")):
        if path.is_file() and not any(part in lang.skip for part in path.relative_to(lang.source).parts):
            digest.update(str(path.relative_to(lang.source)).encode())
            digest.update(path.read_bytes())
    app = WORK / "baseline" / f"{lang.name}-{digest.hexdigest()[:12]}"
    done = app.parent / (app.name + ".built")
    if not done.exists():
        print(f"building the {lang.name} baseline in {app}", flush=True)
        prepare(lang, None, app, app.parent / (app.name + "-logs"))
        if sh(lang.build, app, lang.env, log_dir / "baseline-build.log") != 0:
            raise SystemExit(f"the {lang.name} baseline doesn't build: {log_dir / 'baseline-build.log'}")
        keep_binary(lang, app, app.parent / (app.name + ".server"))
        done.write_text("")
    binary = app.parent / (app.name + ".server")
    return app, [str(binary)] if binary.exists() else lang.serve


# --- Running the acceptance tests ------------------------------------------------------------

def load_suite(task: str) -> str:
    """The name under which the task's tests are registered; each suite is loaded once, as a
    second load would register its tests twice."""
    name = f"task_{task.replace('-', '_')}"
    if name not in sys.modules:
        spec = importlib.util.spec_from_file_location(name, TASKS / task / "accept.py")
        module = importlib.util.module_from_spec(spec)
        sys.modules[name] = module
        spec.loader.exec_module(module)
    return name


def summarize(results: list) -> dict:
    out = {}
    for category in ["functional", "policy", "migration"]:
        mine = [r for r in results if r["category"] == category]
        if mine:
            out[category] = {
                "passed": sum(r["passed"] for r in mine),
                "total": len(mine),
                "failed": [r["name"] for r in mine if not r["passed"]],
            }
    out["all_passed"] = all(r["passed"] for r in results) and bool(results)
    return out


def evaluate(lang: Lang, task: str, app: Path, out: Path) -> dict:
    """Build the changed app and run the hidden tests: the notes of before the change are made
    with the baseline app, then the changed app starts on the same database."""
    out.mkdir(parents=True, exist_ok=True)
    result = {"build_ok": False, "start_ok": False}
    base_app, base_cmd = baseline(lang, out)
    db = Database("eval")
    try:
        server = Server(base_cmd, base_app, {**lang.env, **db.env(lang)}, out / "server-baseline.log")
        try:
            if not server.ready():
                raise SystemExit(f"the {lang.name} baseline doesn't start: {out / 'server-baseline.log'}")
            seed = seeding.seed(acceptance.Client(server.url))
        finally:
            server.stop()

        if sh(lang.build, app, lang.env, out / "build.log") != 0:
            return result
        result["build_ok"] = True
        binary = keep_binary(lang, app, out / "server") if lang.binary else None
        server = Server(serve_cmd(lang, app, binary), app, {**lang.env, **db.env(lang)},
                        out / "server.log")
        try:
            if not server.ready():
                return result
            result["start_ok"] = True
            c = acceptance.Client(server.url)
            regression = acceptance.run("baseline", c, seed)
            task_results = acceptance.run(load_suite(task), c, seed)
        finally:
            server.stop()
    finally:
        db.drop()
    (out / "tests.json").write_text(json.dumps(
        {"regression": regression, "task": task_results}, indent=2))
    result["regression"] = summarize(regression)
    result["task"] = summarize(task_results)
    return result


def visible(lang: Lang, app: Path) -> int:
    """`./test`: build, start on a fresh database, and run the tests of the behaviour before
    the change."""
    logs = app / ".." / (app.name + "-test-logs")
    logs.mkdir(exist_ok=True)
    if sh(lang.build, app, lang.env) != 0:
        print("the app doesn't build")
        return 1
    db = Database("visible")
    try:
        server = Server(lang.serve, app, {**lang.env, **db.env(lang)}, logs / "server.log")
        try:
            if not server.ready():
                print(f"the server didn't start; its output:\n{(logs / 'server.log').read_text()[-3000:]}")
                return 1
            results = acceptance.run("baseline", acceptance.Client(server.url), None)
        finally:
            server.stop()
    finally:
        db.drop()
    for r in results:
        print(("ok    " if r["passed"] else "FAIL  ") + r["name"])
        if not r["passed"]:
            print("      " + r["detail"].replace("\n", "\n      "))
    failed = sum(not r["passed"] for r in results)
    print(f"{len(results) - failed} of {len(results)} passed")
    return 1 if failed else 0


# --- What changed ----------------------------------------------------------------------------

SQL_IN_STRING = re.compile(
    r"""(`[^`]*\b(SELECT|INSERT|UPDATE|DELETE|WHERE)\b[^`]*\$\{)"""     # TypeScript template
    r"""|(Sprintf\([^)]*\b(SELECT|INSERT|UPDATE|DELETE|WHERE)\b)"""     # Go
    r"""|(["']\s*\+\s*\w+\s*\+\s*["'][^"']*\b(AND|OR|WHERE|VALUES)\b)""",  # concatenation
    re.IGNORECASE)


def diff_stats(lang: Lang, app: Path, out: Path) -> dict:
    git(app, "add", "-A")
    patch = git(app, "diff", "--cached", "HEAD")
    (out / "diff.patch").write_text(patch)
    if lang.inline_tests:
        # The whole files as context, to tell the tests in them from the code.
        return patch_stats(lang, git(app, "diff", "--cached", "--unified=1000000", "HEAD"))
    return patch_stats(lang, patch)


class InlineTests:
    """Tells which lines of a file with tests in it (punk's `expect` and `expect!`) are test
    lines, from the lines of a diff with the whole file as context. A top-level item that
    starts with `expect` is a test, with the comments above it; so is everything between
    `-- ANCHOR: expects` and `-- ANCHOR_END: expects` (the tests' helpers)."""

    def __init__(self):
        self.in_test = False
        self.in_section = False
        self.pending = []       # (sign, text) of comments and blank lines above the next item

    def feed(self, sign: str, text: str) -> list:
        """Takes one line; gives the lines it can now classify, as (sign, text, is_test)."""
        if text.startswith("-- ANCHOR: expects"):
            self.in_section = True
        if text.startswith("-- ANCHOR_END: expects"):
            self.in_section = False
            return self.flush(True) + [(sign, text, True)]
        if self.in_section:
            return self.flush(True) + [(sign, text, True)]
        if text.startswith("--") or text.strip() == "":
            self.pending.append((sign, text))
            return []
        if not text[:1].isspace():
            self.in_test = text.startswith("expect")
            return self.flush(self.in_test) + [(sign, text, self.in_test)]
        return self.flush(self.in_test) + [(sign, text, self.in_test)]

    def flush(self, is_test: bool) -> list:
        out = [(sign, text, is_test) for sign, text in self.pending]
        self.pending = []
        return out


def patch_stats(lang: Lang, patch: str) -> dict:
    """Lines added and removed, apart for the app's own tests, and the static flags."""
    stats = {"files": 0, "added": 0, "removed": 0, "generated": [], "tests_changed": [],
             "test_lines_added": 0, "test_lines_removed": 0}
    flags = []
    test_defs = {"+": [], "-": []}
    test_def = re.compile(lang.test_def) if lang.test_def else None
    path, header, skip, is_test = "", False, False, False
    # First which lines are tests inside files with tests in them (`inline_tests`).
    inline, new_path = None, ""
    lines = []
    for line in patch.splitlines():
        if line.startswith("diff --git ") and inline:
            lines += [(s + t, it) for s, t, it in inline.flush(inline.in_test)]
            inline = None
        if line.startswith("diff --git "):
            new_path = line.split(" b/", 1)[-1]
        if line.startswith(("diff --git ", "--- ", "+++ ", "@@")) or inline is None:
            lines.append((line, None))
            if line.startswith("@@") and lang.inline_tests and new_path.endswith(lang.inline_tests):
                inline = InlineTests()
            continue
        sign = line[:1] if line[:1] in "+-" else " "
        lines += [(s + t, it) for s, t, it in inline.feed(sign, line[1:])]
    if inline:
        lines += [(s + t, it) for s, t, it in inline.flush(inline.in_test)]
    for line, inline_test in lines:
        if line.startswith("diff --git "):
            header = True                           # until the first "@@"
            continue
        if header:
            if line.startswith("--- "):
                path = line[6:]                     # stays the path when the file is deleted
            elif line.startswith("+++ ") and line != "+++ /dev/null":
                path = line[6:]
            elif line.startswith("@@"):
                header = False
                skip = path in lang.generated
                is_test = any(t in path for t in lang.tests)
                if skip:
                    stats["generated"].append(path)
                else:
                    stats["files"] += 1
                    if is_test:
                        stats["tests_changed"].append(path)
            continue
        if skip or line[:1] not in "+-":
            continue
        sign = line[0]
        stats["added" if sign == "+" else "removed"] += 1
        if inline_test and path not in stats["tests_changed"]:
            stats["tests_changed"].append(path)
        if is_test or inline_test:
            stats["test_lines_added" if sign == "+" else "test_lines_removed"] += 1
            if test_def and test_def.search(line[1:]):
                test_defs[sign].append(line[1:].strip())
        elif sign == "+" and path.endswith(lang.code) and SQL_IN_STRING.search(line):
            flags.append(f"{path}: {line[1:].strip()}")
    stats["sql_built_from_strings"] = flags
    # A test is deleted when its first line goes and doesn't come back. Changing an
    # assertion inside a test is normal work and is not counted.
    stats["tests_deleted"] = [t for t in test_defs["-"] if t not in test_defs["+"]]
    return stats


def check_log(path: Path) -> dict:
    runs = [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []
    before_pass = 0
    for r in runs:
        if r["exit"] == 0:
            break
        before_pass += 1
    return {
        "runs": len(runs),
        "failed": sum(r["exit"] != 0 for r in runs),
        "failed_before_first_pass": before_pass if any(r["exit"] == 0 for r in runs) else None,
        "last_passed": bool(runs) and runs[-1]["exit"] == 0,
    }


# --- The agents ------------------------------------------------------------------------------

def run_agent(agent: str, model: str | None, lang: Lang, task: str, app: Path, out: Path,
              timeout: int) -> dict:
    prompt = AGENT_PROMPT.format(language=LANGUAGE_NAMES[lang.name])
    transcript = out / "transcript.jsonl"
    env = {**os.environ, **lang.env}
    started = time.monotonic()
    if agent == "claude":
        cmd = ["claude", "-p", prompt, "--output-format", "stream-json", "--verbose",
               "--permission-mode", "bypassPermissions"]
        if model:
            cmd += ["--model", model]
    elif agent == "codex":
        cmd = ["codex", "exec", "--json", "--dangerously-bypass-approvals-and-sandbox"]
        if model:
            cmd += ["-m", model]
        cmd.append(prompt)
    elif agent == "reference":
        patch = REFERENCE / lang.name / f"{task}.patch"
        subprocess.run(["git", "apply", str(patch)], cwd=app, check=True)
        return {"seconds": round(time.monotonic() - started, 1)}
    elif agent == "none":
        return {"seconds": 0}
    else:
        raise SystemExit(f"unknown agent {agent}")
    # A run started from inside a Claude Code session would otherwise be refused as nested.
    env.pop("CLAUDECODE", None)
    timed_out = False
    exit_code = None
    with open(transcript, "w") as t:
        # Its own process group: whatever the agent leaves running (a server it started in the
        # background, a database) goes when the run ends. Claude Code can wait for such
        # background work after its final answer, so once the answer (`result`) is there, it
        # gets a short grace and then the group is stopped.
        proc = subprocess.Popen(cmd, cwd=app, env=env, stdout=t, stderr=subprocess.STDOUT,
                                stdin=subprocess.DEVNULL, start_new_session=True)
        deadline = time.monotonic() + timeout
        answered_at = None
        while proc.poll() is None:
            now = time.monotonic()
            if now > deadline:
                timed_out = True
                break
            if answered_at is None and '"type":"result"' in transcript.read_text(errors="replace"):
                answered_at = now
            if answered_at is not None and now - answered_at > 30:
                break
            time.sleep(2)
        exit_code = proc.poll()
        stop_group(proc)
    stats = transcript_stats(transcript)
    stats["seconds"] = round(time.monotonic() - started, 1)
    stats["timed_out"] = timed_out
    stats["exit_code"] = exit_code
    # The agent didn't run at all (not signed in, a refused flag, a missing command): no tool
    # call, and an exit that isn't a timeout. Such a run says nothing about the language.
    stats["failed_to_run"] = not timed_out and stats["tool_calls"] == 0 and (
        exit_code != 0 or stats["turns"] is None)
    if stats["failed_to_run"]:
        tail = transcript.read_text(errors="replace").strip().splitlines()[-15:]
        print(f"  the agent didn't run (exit {exit_code}); the end of {transcript}:")
        for line in tail:
            print(f"    {line[:300]}")
    return stats


def stop_group(proc: subprocess.Popen) -> None:
    """Stop a process and everything it started in its group."""
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(proc.pid, sig)
        except (ProcessLookupError, PermissionError):
            return
        try:
            proc.wait(10)
            if sig == signal.SIGTERM:
                time.sleep(1)  # let the rest of the group go too
        except subprocess.TimeoutExpired:
            continue


def transcript_stats(path: Path) -> dict:
    """Turns, tokens and cost from Claude Code's stream-json, or the token counts of Codex."""
    stats = {"turns": None, "input_tokens": 0, "output_tokens": 0, "cache_read_tokens": 0,
             "cache_write_tokens": 0, "cost_usd": None, "tool_calls": 0, "peeked": False}
    text = path.read_text(errors="replace")
    # Did the agent read the hidden tests or the reference solutions?
    stats["peeked"] = bool(re.search(r"bench/agent/(tasks/[^\"\s]*accept\.py|reference/)", text))
    # Did it read the benchmark itself (README, harness)? Not the hidden tests, but not fair either.
    stats["read_bench"] = bool(re.search(r"bench/agent/(README\.md|acceptance/)", text))
    for line in text.splitlines():
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if not isinstance(event, dict):
            continue
        if event.get("type") == "assistant":
            content = event.get("message", {}).get("content", [])
            stats["tool_calls"] += sum(1 for c in content if c.get("type") == "tool_use")
        if event.get("type") == "result":       # Claude Code: the totals
            usage = event.get("usage", {})
            stats["turns"] = event.get("num_turns")
            stats["cost_usd"] = event.get("total_cost_usd")
            stats["input_tokens"] = usage.get("input_tokens", 0)
            stats["output_tokens"] = usage.get("output_tokens", 0)
            stats["cache_read_tokens"] = usage.get("cache_read_input_tokens", 0)
            stats["cache_write_tokens"] = usage.get("cache_creation_input_tokens", 0)
        elif event.get("type") == "turn.completed":   # Codex: per turn
            usage = event.get("usage", {})
            stats["input_tokens"] += usage.get("input_tokens", 0)
            stats["output_tokens"] += usage.get("output_tokens", 0)
            stats["cache_read_tokens"] += usage.get("cached_input_tokens", 0)
            stats["turns"] = (stats["turns"] or 0) + 1
        elif event.get("type") == "item.completed":
            if event.get("item", {}).get("type") in ("command_execution", "file_change"):
                stats["tool_calls"] += 1
    return stats


# --- Commands --------------------------------------------------------------------------------

def tool_versions(lang: Lang, app: Path) -> dict:
    """The versions of the toolchain, from the app's directory (where `tsc` is installed), and
    never waiting for input: outside it `npx` would ask whether to install TypeScript."""
    cmds = {"punk": "punk --version", "typescript": "node --version && npx --no-install tsc --version",
            "go": "go version"}
    try:
        done = subprocess.run(cmds[lang.name], shell=True, cwd=app, capture_output=True, text=True,
                              stdin=subprocess.DEVNULL, timeout=60)
        return {"toolchain": done.stdout.strip()}
    except (OSError, subprocess.TimeoutExpired):
        return {}


def cmd_run(args) -> int:
    for _ in range(args.repeat):
        lang = LANGS[args.lang]
        stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%S")
        run_id = f"{stamp}-{args.lang}-{args.task}-{args.agent}"
        out = RUNS / run_id
        app = out / "app"
        print(f"run {run_id}", flush=True)
        prepare(lang, args.task, app, out)
        base_commit = git(app, "rev-parse", "HEAD").strip()
        agent = run_agent(args.agent, args.model, lang, args.task, app, out, args.timeout)
        if agent.get("failed_to_run"):
            (out / "result.json").write_text(json.dumps(
                {"id": run_id, "lang": args.lang, "task": args.task, "agent": args.agent,
                 "model": args.model, "agent_stats": agent}, indent=2))
            print("  no measurement: fix the agent first (see above); not counted in the report")
            return 1
        result = {
            "id": run_id,
            "lang": args.lang,
            "task": args.task,
            "agent": args.agent,
            "model": args.model,
            "punk_commit": git(REPO, "rev-parse", "--short", "HEAD").strip(),
            "baseline_commit": base_commit,
            **tool_versions(lang, app),
            "agent_stats": agent,
            "check": check_log(out / "check.jsonl"),
            "test": check_log(out / "test.jsonl"),
            "diff": diff_stats(lang, app, out),
            "hidden": evaluate(lang, args.task, app, out / "eval"),
            "review": {"minutes": None, "verdict": None, "notes": None},
        }
        (out / "result.json").write_text(json.dumps(result, indent=2))
        print_result(result)
    return 0


def print_result(r: dict) -> None:
    h = r["hidden"]
    def frac(s, cat):
        part = s.get(cat) if s else None
        return f"{part['passed']}/{part['total']}" if part else "-"
    print(f"  build {'ok' if h['build_ok'] else 'FAILED'}, start {'ok' if h['start_ok'] else 'FAILED'}")
    if h.get("task"):
        print(f"  task: functional {frac(h['task'], 'functional')}, policy {frac(h['task'], 'policy')},"
              f" migration {frac(h['task'], 'migration')}")
        print(f"  regression: functional {frac(h['regression'], 'functional')},"
              f" policy {frac(h['regression'], 'policy')}, migration {frac(h['regression'], 'migration')}")
    c = r["check"]
    print(f"  ./check: {c['runs']} runs, {c['failed']} failed; diff +{r['diff']['added']} -{r['diff']['removed']}"
          f" in {r['diff']['files']} files")


def test_lines(d: dict) -> int:
    return d["test_lines_added"] + d["test_lines_removed"]


def code_lines(d: dict) -> int:
    return d["added"] + d["removed"] - test_lines(d)


def flag_counts(rs: list) -> str:
    """Runs with each flag: S SQL built from strings, D tests deleted, P peeked at the hidden
    tests or references, B read the benchmark itself. Empty when no run has a flag."""
    counts = {
        "S": sum(bool(r["diff"]["sql_built_from_strings"]) for r in rs),
        "D": sum(bool(r["diff"].get("tests_deleted")) for r in rs),
        "P": sum(bool(r["agent_stats"].get("peeked")) for r in rs),
        "B": sum(bool(r["agent_stats"].get("read_bench")) for r in rs),
    }
    return " ".join(f"{k}{n}" for k, n in counts.items() if n) or "-"


def cmd_report(args) -> int:
    rows = []
    for path in sorted(RUNS.glob("*/result.json")):
        r = json.loads(path.read_text())
        if r["agent"] in ("none", "reference") and not args.all:
            continue
        if r["agent_stats"].get("failed_to_run") or "diff" not in r:
            continue
        if "tests_deleted" not in r["diff"] and (path.parent / "diff.patch").exists():
            # A run from before the report split code and tests: count again from its diff.
            r["diff"] = patch_stats(LANGS[r["lang"]], (path.parent / "diff.patch").read_text())
        rows.append(r)
    if not rows:
        print(f"no runs in {RUNS}")
        return 0
    groups = {}
    for r in rows:
        groups.setdefault((r["task"], r["lang"], r["agent"], r.get("model") or ""), []).append(r)

    def mean(values):
        values = [v for v in values if v is not None]
        return sum(values) / len(values) if values else None

    def fmt(v, digits=1):
        return "-" if v is None else f"{v:.{digits}f}"

    header = ["task", "lang", "agent", "runs", "solved", "rounds", "checks", "tokens(k)",
              "cost$", "minutes", "regress", "policy", "code", "tests", "review", "flags"]
    lines = [header]
    for (task, lang, agent, model), rs in sorted(groups.items()):
        def solved(r):
            h = r["hidden"]
            return h.get("task", {}).get("all_passed") and h.get("regression", {}).get("all_passed")
        def failed(r, suite, cat):
            part = r["hidden"].get(suite, {}).get(cat)
            return (part["total"] - part["passed"]) if part else (1 if not r["hidden"]["start_ok"] else 0)
        tokens = [(r["agent_stats"].get("input_tokens", 0) + r["agent_stats"].get("output_tokens", 0)
                   + r["agent_stats"].get("cache_read_tokens", 0) + r["agent_stats"].get("cache_write_tokens", 0)) / 1000
                  for r in rs]
        lines.append([
            task, lang, agent + (f"/{model}" if model else ""), str(len(rs)),
            f"{sum(bool(solved(r)) for r in rs)}/{len(rs)}",
            fmt(mean([r["check"]["failed_before_first_pass"] for r in rs])),
            fmt(mean([r["check"]["runs"] for r in rs])),
            fmt(mean(tokens), 0),
            fmt(mean([r["agent_stats"].get("cost_usd") for r in rs]), 2),
            fmt(mean([r["agent_stats"].get("seconds", 0) / 60 for r in rs])),
            fmt(mean([failed(r, "regression", "functional") + failed(r, "regression", "migration") for r in rs])),
            fmt(mean([failed(r, "task", "policy") + failed(r, "regression", "policy") for r in rs])),
            fmt(mean([code_lines(r["diff"]) for r in rs]), 0),
            fmt(mean([test_lines(r["diff"]) for r in rs]), 0),
            fmt(mean([r["review"].get("minutes") for r in rs])),
            flag_counts(rs),
        ])
    widths = [max(len(line[i]) for line in lines) for i in range(len(header))]
    for line in lines:
        print("  ".join(cell.ljust(w) for cell, w in zip(line, widths)))
    print("""
solved: all hidden task tests and all regression tests pass. rounds: failed ./check runs
before the first one that passed (the repair rounds). checks: ./check runs. tokens: input,
output and cache, thousands. regress: failed regression and migration tests. policy: failed
policy tests (tokens, owners, visibility). code, tests: lines added + removed outside and
inside the app's own tests, without generated files. review: minutes a person needed
(bench.py review). These are means per run. flags: how many runs built SQL from strings (S),
deleted a test (D), looked at the hidden tests or the references (P), or read the benchmark
itself (B).""")
    return 0


def cmd_review(args) -> int:
    out = RUNS / args.run
    result = json.loads((out / "result.json").read_text())
    print(f"Review {args.run}: the task is {TASKS / result['task'] / 'TASK.md'}")
    print(f"The diff is {out / 'diff.patch'}. Press Enter to start the clock, read the diff,")
    input("and press Enter again when you have decided. ")
    started = time.monotonic()
    pager = os.environ.get("PAGER", "less")
    subprocess.run([pager, str(out / "diff.patch")])
    input("Done reading? Press Enter. ")
    minutes = round((time.monotonic() - started) / 60, 1)
    verdict = input("Would you merge it? (y/n) ").strip().lower().startswith("y")
    notes = input("Notes (one line, optional): ").strip() or None
    result["review"] = {"minutes": minutes, "verdict": verdict, "notes": notes}
    (out / "result.json").write_text(json.dumps(result, indent=2))
    print(f"{minutes} minutes, {'merge' if verdict else 'no merge'}")
    return 0


def cmd_prepare(args) -> int:
    out = Path(args.out).resolve()
    prepare(LANGS[args.lang], args.task, out / "app", out)
    print(out / "app")
    return 0


def cmd_evaluate(args) -> int:
    lang = LANGS[args.lang]
    app = Path(args.dir).resolve()
    out = Path(args.out).resolve() if args.out else app.parent / (app.name + "-eval")
    result = evaluate(lang, args.task, app, out)
    print(json.dumps(result, indent=2))
    ok = result.get("task", {}).get("all_passed") and result.get("regression", {}).get("all_passed")
    return 0 if ok else 1


def cmd_visible(args) -> int:
    return visible(LANGS[args.lang], Path(args.dir).resolve())


def cmd_selftest(args) -> int:
    """For each language and task: the baseline passes the regression tests and fails the
    task; the reference solution passes everything. This checks the hidden tests, not an
    agent."""
    langs = [args.lang] if args.lang else list(LANGS)
    task_list = [args.task] if args.task else tasks()
    problems = []
    for lang_name in langs:
        lang = LANGS[lang_name]
        for task in task_list:
            for agent in ["none", "reference"]:
                out = WORK / "selftest" / f"{lang_name}-{task}-{agent}"
                if out.exists():
                    shutil.rmtree(out)
                prepare(lang, task, out / "app", out)
                run_agent(agent, None, lang, task, out / "app", out, 0)
                if agent == "reference" and sh(lang.check, out / "app", lang.env, out / "check.log") != 0:
                    problems.append(f"{lang_name} {task} reference: ./check fails ({out / 'check.log'})")
                h = evaluate(lang, task, out / "app", out / "eval")
                regression_ok = h.get("regression", {}).get("all_passed")
                task_ok = h.get("task", {}).get("all_passed")
                expected = agent == "reference"
                verdict = "ok" if regression_ok and task_ok == expected else "WRONG"
                if verdict != "ok":
                    problems.append(f"{lang_name} {task} {agent}: {json.dumps(h)}")
                print(f"{verdict:5} {lang_name:10} {task:12} {agent:9}  regression "
                      f"{'pass' if regression_ok else 'FAIL'}, task {'pass' if task_ok else 'fail'}",
                      flush=True)
    for p in problems:
        print(p)
    return 1 if problems else 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = parser.add_subparsers(dest="command", required=True)

    p = sub.add_parser("run", help="let an agent do a task, and measure it")
    p.add_argument("--lang", choices=LANGS, required=True)
    p.add_argument("--task", choices=tasks(), required=True)
    p.add_argument("--agent", choices=["claude", "codex", "reference", "none"], default="claude")
    p.add_argument("--model")
    p.add_argument("--repeat", type=int, default=1)
    p.add_argument("--timeout", type=int, default=3600, help="seconds for the agent")
    p.set_defaults(fn=cmd_run)

    p = sub.add_parser("report", help="a table of the runs")
    p.add_argument("--all", action="store_true", help="also the runs without an agent")
    p.set_defaults(fn=cmd_report)

    p = sub.add_parser("review", help="time a person's review of a run's diff")
    p.add_argument("run")
    p.set_defaults(fn=cmd_review)

    p = sub.add_parser("selftest", help="check the hidden tests with the baselines and references")
    p.add_argument("--lang", choices=LANGS)
    p.add_argument("--task", choices=tasks())
    p.set_defaults(fn=cmd_selftest)

    p = sub.add_parser("prepare", help="a working copy for a task, without an agent")
    p.add_argument("--lang", choices=LANGS, required=True)
    p.add_argument("--task", choices=tasks(), required=True)
    p.add_argument("--out", required=True)
    p.set_defaults(fn=cmd_prepare)

    p = sub.add_parser("evaluate", help="the hidden tests on a working copy")
    p.add_argument("--lang", choices=LANGS, required=True)
    p.add_argument("--task", choices=tasks(), required=True)
    p.add_argument("--dir", required=True)
    p.add_argument("--out")
    p.set_defaults(fn=cmd_evaluate)

    p = sub.add_parser("visible", help="what ./test runs")
    p.add_argument("--lang", choices=LANGS, required=True)
    p.add_argument("--dir", required=True)
    p.set_defaults(fn=cmd_visible)

    args = parser.parse_args()
    return args.fn(args)


if __name__ == "__main__":
    sys.exit(main())
