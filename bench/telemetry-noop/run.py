#!/usr/bin/env python3
"""Paired real-handler comparison: feature off versus OTLP opted in, endpoint unset."""
import argparse
import contextlib
import datetime
import hashlib
import json
import math
import os
import pathlib
import platform
import random
import shutil
import statistics
import subprocess
import sys
import tempfile
import tomllib

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[1]
PUNK = ROOT / "zig-out/bin/punk"
VARIANTS = ("feature_off", "otel_unset")


def command(args, cwd=ROOT, env=None, capture=False):
    return subprocess.run([str(x) for x in args], cwd=cwd, env=env, check=True,
                          stdout=subprocess.PIPE if capture else sys.stderr, text=True)


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def prepare(work, env):
    app = work / "app"
    command([PUNK, "new", "server", "telemetry-noop-bench", app], env=env)
    manifest = app / "punk.toml"
    base = manifest.read_text()
    assert base.count("log = true") == 1
    # This reviewed fixture needs only Clock.now!, not logging or app egress.
    base = base.replace("log = true", "clock = true")
    source = app / "src/Main.punk"
    shutil.copyfile(HERE / "Main.punk", source)
    wiring = app / ".punk/host"
    package = tomllib.loads((wiring / "Cargo.toml").read_text())
    backend = pathlib.Path(package["dependencies"]["punk-server"]["path"]).resolve()
    assert backend == ROOT / "platforms/server/host", "benchmark must use this checkout's host"
    binary_source = wiring / "src/bin/telemetry-noop.rs"
    binary_source.parent.mkdir()
    shutil.copyfile(HERE / "runner.rs", binary_source)
    binaries = {}
    features = {}
    for variant in VARIANTS:
        enabled = variant == "otel_unset"
        manifest.write_text(base + ("\n[telemetry]\notlp = true\n" if enabled else ""))
        command([PUNK, "fmt", "src/Main.punk"], app, env)
        assert source.read_bytes() == (HERE / "Main.punk").read_bytes(), "format the benchmark fixture in project context"
        command([PUNK, "check", "--schema", "src/Main.punk"], app, env)
        checked = json.loads(command([PUNK, "check", "--json", "src/Main.punk"], app, env, True).stdout)
        assert checked["errors"] == checked["warnings"] == 0
        if not enabled:
            command([PUNK, "test"], app, env)
        args = ["cargo", "build", "--locked", "--release", "--bin", "telemetry-noop",
                "--message-format=json-render-diagnostics"]
        if enabled:
            args += ["--features", "otel"]
        built = command(args, wiring, env, True)
        artifacts = [json.loads(line) for line in built.stdout.splitlines()]
        host = [item for item in artifacts if item.get("reason") == "compiler-artifact"
                and item["target"]["name"] == "punk_server"]
        assert len(host) == 1
        features[variant] = host[0]["features"]
        assert "sim" not in features[variant], "measure a production binary, not a dev/example target"
        assert ("otel" in features[variant]) == enabled
        binary = work / variant
        shutil.copyfile(pathlib.Path(env["CARGO_TARGET_DIR"]) / "release/telemetry-noop", binary)
        binary.chmod(0o755)
        binaries[variant] = binary
    return binaries, features, package["profile"]["release"]


@contextlib.contextmanager
def affinity(cpu):
    if not hasattr(os, "sched_getaffinity"):
        if cpu is not None:
            raise ValueError("CPU affinity is unavailable on this platform")
        yield {"supported": False}
        return
    original = os.sched_getaffinity(0)
    selected = max(original) if cpu is None else cpu
    if selected not in original:
        raise ValueError("selected CPU is outside the allowed affinity set")
    os.sched_setaffinity(0, {selected})
    try:
        yield {"supported": True, "cpu": selected, "allowed_before_count": len(original)}
    finally:
        os.sched_setaffinity(0, original)


def sample(binary, variant, workload, iterations, warmup, env):
    data = json.loads(command([binary, workload, iterations, warmup], env=env, capture=True).stdout)
    assert data["workload"] == workload and data["iterations"] == iterations
    assert data["otel_feature"] == data["declared"] == (variant == "otel_unset")
    assert data["checksum"] == iterations * 202 and data["elapsed_ns"] > 0
    assert data["random_draws"] == data["roc_bytes_delta"] == 0
    assert data["workers_before"] in (None, 0) and data["workers_after"] in (None, 0)
    return data


def quantile(values, fraction):
    position = (len(values) - 1) * fraction
    low, high = math.floor(position), math.ceil(position)
    return values[low] + (values[high] - values[low]) * (position - low)


def summarize(samples, iterations, seed):
    before = [row["feature_off_ns"] / iterations for row in samples]
    after = [row["otel_unset_ns"] / iterations for row in samples]
    ratios = [right / left for left, right in zip(before, after)]
    rng = random.Random(seed)
    bootstrap = sorted(statistics.median(rng.choices(ratios, k=len(ratios))) for _ in range(5000))
    baseline = statistics.median(before)
    return {
        "feature_off_median_ns_per_request": baseline,
        "otel_unset_median_ns_per_request": statistics.median(after),
        "paired_median_change_percent": (statistics.median(ratios) - 1) * 100,
        "paired_bootstrap_95_percent": [(quantile(bootstrap, q) - 1) * 100 for q in (0.025, 0.975)],
        "feature_off_mad_percent": statistics.median(abs(value - baseline) for value in before) / baseline * 100,
    }


def measure(binaries, args, env):
    result = {}
    rng = random.Random(args.seed)
    for workload in ("plain", "clock"):
        pilot = {variant: sample(binary, variant, workload, 10_000, 10_000, env)
                 for variant, binary in binaries.items()}
        if args.smoke:
            iterations, warmup, rounds = 2_000, 1_000, 2
        else:
            ns_each = max(data["elapsed_ns"] / 10_000 for data in pilot.values())
            iterations = max(10_000, min(2_000_000, round(args.target_ms * 1_000_000 / ns_each)))
            warmup, rounds = 10_000, args.rounds
        order = [i % 2 for i in range(rounds)]
        rng.shuffle(order)
        rows = []
        for index, first in enumerate(order):
            variants = VARIANTS if first == 0 else tuple(reversed(VARIANTS))
            row = {"round": index, "first": variants[0]}
            for variant in variants:
                data = sample(binaries[variant], variant, workload, iterations, warmup, env)
                row[variant + "_ns"] = data["elapsed_ns"]
            rows.append(row)
        result[workload] = {"iterations_per_sample": iterations, "warmup": warmup,
                            "summary": summarize(rows, iterations, args.seed), "samples": rows}
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--smoke", action="store_true", help="functional CI check; timings are not performance evidence")
    parser.add_argument("--rounds", type=int, default=30)
    parser.add_argument("--target-ms", type=float, default=200)
    parser.add_argument("--seed", type=int, default=331)
    parser.add_argument("--cpu", type=int)
    parser.add_argument("--output", type=pathlib.Path)
    args = parser.parse_args()
    if not 10 <= args.rounds <= 200 or not 50 <= args.target_ms <= 2000:
        parser.error("use 10–200 rounds and 50–2000 target milliseconds")
    if not PUNK.is_file():
        parser.error("build this checkout with zig build first")
    env = {key: value for key, value in os.environ.items() if not key.startswith(("OTEL_", "PUNK_"))}
    overrides = [key for key, value in env.items() if value and
                 (key in ("RUSTFLAGS", "CARGO_ENCODED_RUSTFLAGS", "CARGO_BUILD_TARGET")
                  or key.startswith("CARGO_PROFILE_RELEASE_"))]
    if overrides:
        parser.error("unset build overrides for a controlled comparison: " + ", ".join(sorted(overrides)))
    env["PUNK"] = str(PUNK)
    env["PUNK_APP_NAME"] = "telemetry-noop-bench"
    toolchain = tomllib.loads((ROOT / "platforms/server/host/rust-toolchain.toml").read_text())
    env["RUSTUP_TOOLCHAIN"] = toolchain["toolchain"]["channel"]
    with tempfile.TemporaryDirectory(prefix="punk-telemetry-noop-") as temporary:
        work = pathlib.Path(temporary)
        target = pathlib.Path(env.get("CARGO_TARGET_DIR", work / "target"))
        env["CARGO_TARGET_DIR"] = str(target if target.is_absolute() else ROOT / target)
        binaries, features, release_profile = prepare(work, env)
        with affinity(args.cpu) as cpu:
            workloads = measure(binaries, args, env)
        dirty = command(["git", "status", "--porcelain"], capture=True).stdout.strip()
        cpu_info = pathlib.Path("/proc/cpuinfo")
        model = next((line.split(":", 1)[1].strip() for line in cpu_info.read_text().splitlines()
                      if line.startswith("model name")), None) if cpu_info.exists() else None
        report = {
            "mode": "smoke" if args.smoke else "measurement",
            "utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
            "revision": command(["git", "rev-parse", "HEAD"], capture=True).stdout.strip(),
            "dirty": bool(dirty), "system": platform.system(), "kernel": platform.release(),
            "machine": platform.machine(), "cpu_model": model, "affinity": cpu,
            "rustc": command([env.get("RUSTC", "rustc"), "--version"], env=env, capture=True).stdout.strip(),
            "compiler_sha256": sha256(ROOT / "zig-out/libexec/punk"),
            "fixture_sha256": sha256(HERE / "Main.punk"), "runner_sha256": sha256(HERE / "runner.rs"),
            "harness_sha256": sha256(pathlib.Path(__file__)),
            "binary_sha256": {name: sha256(path) for name, path in binaries.items()},
            "host_features": features, "rust_release_profile": release_profile,
            "target_ms": None if args.smoke else args.target_ms,
            "seed": args.seed, "bootstrap_resamples": 5000,
            "checks": {"responses": True, "no_random_draws": True, "no_roc_leak": True,
                       "exporter_thread_check": "procfs" if platform.system() == "Linux" else "unavailable"},
            "workloads": workloads,
        }
    if args.output:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(report, indent=2) + "\n")
    for workload, data in workloads.items():
        stats = data["summary"]
        print(f"telemetry-noop {workload}: off={stats['feature_off_median_ns_per_request']:.1f} ns/request "
              f"unset={stats['otel_unset_median_ns_per_request']:.1f}; "
              f"paired change={stats['paired_median_change_percent']:+.2f}% "
              f"interval={stats['paired_bootstrap_95_percent']}")
    print("telemetry-noop: response, feature selection, no-ID, no-leak and exporter-thread checks passed")


if __name__ == "__main__":
    main()
