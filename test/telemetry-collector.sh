#!/bin/sh
# ADR 0031 protocol conformance: a real, pinned official Collector must decode
# the Rust fixture. No compiler, app, database, external collector or TLS needed.
# PUNK_CONTAINER_ENGINE=podman selects Podman; the default is Docker.
# PUNK_TELEMETRY_TEST_PORT may select a host port (default: an allocated port).
set -eu
engine=${PUNK_CONTAINER_ENGINE:-docker}
work=$(mktemp -d)
cid=
cleanup() {
    if [ -n "$cid" ]; then "$engine" rm -f "$cid" > /dev/null 2>&1 || true; fi
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
name=${PUNK_TELEMETRY_TEST_CONTAINER:-punk-otel-protocol-$(basename "$work")}
cat > "$work/collector.yaml" <<'EOF'
receivers:
  otlp:
    protocols:
      http:
        endpoint: 0.0.0.0:4318
exporters:
  debug:
    verbosity: detailed
service:
  pipelines:
    traces:
      receivers: [otlp]
      exporters: [debug]
    metrics:
      receivers: [otlp]
      exporters: [debug]
EOF
chmod 644 "$work/collector.yaml"
cargo run --quiet --locked --manifest-path platforms/server/telemetry/Cargo.toml \
    --example fixture > "$work/traces.json"
cargo run --quiet --locked --manifest-path platforms/server/telemetry/Cargo.toml \
    --example metrics_fixture > "$work/metrics.json"
cargo run --quiet --locked --manifest-path platforms/server/telemetry/Cargo.toml \
    --example metrics_overflow_fixture > "$work/overflow.json"
cid=$("$engine" run --rm -d --name "$name" --security-opt label=disable \
    -p "127.0.0.1:${PUNK_TELEMETRY_TEST_PORT:-}:4318" \
    -v "$work/collector.yaml:/etc/otelcol/config.yaml:ro" \
    ghcr.io/open-telemetry/opentelemetry-collector-releases/opentelemetry-collector:0.167.0@sha256:5aa3a4501ec3748a48ec7bc1558ce8803d8250f3f859cd8fbc789f3f771dac83 \
    --config=/etc/otelcol/config.yaml)
address=$("$engine" port "$cid" 4318/tcp)
python3 -I test/telemetry-collector.py "$engine" "$cid" "$address" "$work/traces.json" \
    "$work/metrics.json" "$work/overflow.json"

if [ -n "${PUNK_TELEMETRY_HERMIT_FIXTURE:-}" ]; then
    python3 -I test/telemetry-hermit.py "$engine" "$cid" "$address" \
        "${HERMIT_LOADER:?}" "$PUNK_TELEMETRY_HERMIT_FIXTURE" "${PUNK_SECRETS:?}"
fi
