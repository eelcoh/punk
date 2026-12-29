# @app@ as a container: one static program (Rust and the compiled punk app,
# linked against musl) on an image with nothing else in it but certificates.
#
#     docker build -t @app@ .
#
# See README.md for the run command and app settings. The image builds on
# Linux or macOS for the local architecture. Use `--platform linux/amd64`
# to target x86-64.

# The build: Rust (matching rust-toolchain.toml, pinned by multi-arch digest),
# punk-lang (from its release, checked against SHA256SUMS), and a C compiler
# for musl (the TLS library has a little C).
FROM rust:1.97.1-slim-trixie@sha256:8e8cf8f7fd54a2d23d5a743b3a03f56e26b6c774276c33fa0595111704ebb15c AS build
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl musl-tools \
    && rm -rf /var/lib/apt/lists/*
# The image's Rust is the one the platforms use; without its extras (rustfmt, clippy).
ENV RUSTUP_TOOLCHAIN=@rust@
ARG PUNK_VERSION=@version@
ARG PUNK_INSTALL_SHA256=@install_sha256@
# A punk archive in this folder instead of a release (to try an unreleased punk).
ARG PUNK_ARCHIVE=
WORKDIR /app
COPY . .
RUN if [ -n "$PUNK_ARCHIVE" ]; then export PUNK_ARCHIVE="/app/$PUNK_ARCHIVE"; fi \
    && { test -n "$PUNK_INSTALL_SHA256" || { echo "PUNK_INSTALL_SHA256 must be set to verify install.sh" >&2; exit 1; }; } \
    && curl --proto '=https' -fsSL "https://raw.githubusercontent.com/eelcoh/punk/$PUNK_VERSION/install.sh" -o /tmp/install.sh \
    && echo "$PUNK_INSTALL_SHA256  /tmp/install.sh" | sha256sum -c - \
    && PUNK_VERSION="$PUNK_VERSION" PUNK_HOME=/opt/punk PUNK_BIN_DIR=/usr/local/bin sh /tmp/install.sh \
    && rm -f /tmp/install.sh
RUN target="$(uname -m)-unknown-linux-musl" host=.punk/host \
    && { [ -f "$host/Cargo.toml" ] || host=server; } \
    && features="$(punk host-features)" \
    && export PUNK_APP_NAME="$(punk host-name)" \
    && cd "$host" \
    && { [ ! -f .cargo/punk-vendor-version ] || ln -s /opt/punk/current/share/punk/vendor vendor; } \
    && rustup target add "$target" \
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
