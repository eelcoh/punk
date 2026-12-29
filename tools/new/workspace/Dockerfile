# @app@ as a container: one static program (Rust and the compiled punk app,
# linked against musl) on an image with nothing else in it but certificates.
#
# Run from the workspace root:
#
#     docker build -f @member@/Dockerfile -t @app@ .
#
# The build reads `[workspace] punk` from the root punk.toml and copies only
# this app and the libraries under libs/ that it depends on. When @member@
# starts depending on another library under libs/, add a `COPY libs/<name>`
# line below. The image builds on Linux or macOS for the local architecture.
# Use `--platform linux/amd64` to target x86-64.

# The build: Rust (matching rust-toolchain.toml, pinned by multi-arch digest),
# punk-lang (from the release pinned in the root punk.toml, checked against
# SHA256SUMS), and a C compiler for musl (the TLS library has a little C).
FROM rust:1.97.1-slim-trixie@sha256:8e8cf8f7fd54a2d23d5a743b3a03f56e26b6c774276c33fa0595111704ebb15c AS build
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl musl-tools \
    && rm -rf /var/lib/apt/lists/*
# The image's Rust is the one the platforms use; without its extras (rustfmt, clippy).
ENV RUSTUP_TOOLCHAIN=@rust@
RUN rustup target add "$(uname -m)-unknown-linux-musl"
ARG PUNK_VERSION=@version@
ARG PUNK_INSTALL_SHA256=@install_sha256@
# A punk archive at the workspace root instead of a release (to try an unreleased punk).
ARG PUNK_ARCHIVE=
WORKDIR /workspace
COPY punk.toml ${PUNK_ARCHIVE:-punk.toml} ./
RUN set -eu \
    && pin=$(awk -F'"' '/^[[:space:]]*\[workspace\]/{w=1;next} /^[[:space:]]*\[/{w=0} w && /^[[:space:]]*punk[[:space:]]*=/{print $2; exit}' punk.toml) \
    && { test -n "$pin" || { echo "workspace punk.toml is missing [workspace] punk" >&2; exit 1; }; } \
    && case "$pin" in \
        v*) version="$pin" ;; \
        [0-9]*) version="v$pin" ;; \
        dev) [ -n "$PUNK_ARCHIVE" ] || { echo 'workspace pins punk = "dev": pass --build-arg PUNK_ARCHIVE=<archive>' >&2; exit 1; }; version="$PUNK_VERSION" ;; \
        *) echo "unsupported [workspace] punk pin: $pin" >&2; exit 1 ;; \
    esac \
    && if [ -n "$PUNK_ARCHIVE" ]; then export PUNK_ARCHIVE="/workspace/$PUNK_ARCHIVE"; fi \
    && { test -n "$PUNK_INSTALL_SHA256" || { echo "PUNK_INSTALL_SHA256 must be set to verify install.sh" >&2; exit 1; }; } \
    && curl --proto '=https' -fsSL "https://raw.githubusercontent.com/eelcoh/punk/$version/install.sh" -o /tmp/install.sh \
    && echo "$PUNK_INSTALL_SHA256  /tmp/install.sh" | sha256sum -c - \
    && PUNK_VERSION="$version" PUNK_HOME=/opt/punk PUNK_BIN_DIR=/usr/local/bin sh /tmp/install.sh \
    && rm -f /tmp/install.sh \
    && { [ -z "$PUNK_ARCHIVE" ] || rm -f "$PUNK_ARCHIVE"; } \
    && printf '[workspace]\npunk = "%s"\nmembers = ["@member@"]\n' "$pin" > punk.toml
@workspace-libs@
COPY @member@ ./@member@
RUN target="$(uname -m)-unknown-linux-musl" \
    && (cd "@member@" && punk check) \
    && cd "@member@" \
    && features="$(punk host-features)" \
    && export PUNK_APP_NAME="$(punk host-name)" \
    && cd .punk/host \
    && { [ ! -f .cargo/punk-vendor-version ] || [ -e vendor ] || ln -s /opt/punk/current/share/punk/vendor vendor; } \
    && set -- \
    && if [ -n "$features" ]; then set -- --features "$features"; fi \
    && cargo build --release --locked --target "$target" "$@" \
    && cp "target/$target/release/@app@" /@app@

# The image: the program, as a user without rights, and nothing to run but it.
FROM gcr.io/distroless/static-debian12:nonroot@sha256:afa5c872c891853ca7fcf1f12c3edb23f7eeef36189728842dd51042ff57f7ab
COPY --from=build /@app@ /@app@
ENV HOST=0.0.0.0 PORT=8080
# Configure external HTTP probes: /livez (liveness), /readyz (readiness).
# Both have empty bodies. Startup and database outages give readiness 503.
# This image contains no shell or HTTP client for an in-image HEALTHCHECK.
EXPOSE 8080
USER nonroot
ENTRYPOINT ["/@app@"]
