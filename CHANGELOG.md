# Changelog

## Unreleased

### Breaking changes

- **Shadowing is rejected ([#258](https://github.com/eelcoh/punk/issues/258)).** A local binding, pattern variable, or parameter may no longer reuse an in-scope name, including a top-level definition. Rename the inner binding when upgrading an affected app.

- **No prebuilt macOS Intel releases ([#247](https://github.com/eelcoh/punk/issues/247)):** Prebuilt release archives for macOS Intel (`macos-x86_64`) are no longer published. Published releases cover Linux (`x86_64`, `aarch64`) and macOS Apple silicon (`aarch64`). On an Intel Mac, build from source (`zig build` and `sh test/setup.sh` with Zig 0.17.1 and Rust); `install.sh` continues to detect Rosetta shells on Apple silicon and fetch the `aarch64` build.
- **Hermit unikernel secret delivery ([ADR 0026](docs/adr/0026-hermit-secret-channel.md), [#243](https://github.com/eelcoh/punk/issues/243)):** Hermit servers now refuse secrets passed on the kernel command line (`-append` / `boot_args`: `DATABASE_URL`, `DATABASE_OWNER_URL`, `DATABASE_CLIENT_KEY`, `MONGO_URL`, or declared `SETTINGS` keys) and fail closed with no fallback. Use the updated `.punk/host/unikernel.sh` (backed by the new `libexec/punk-secrets` helper) or provide the JSON secret bundle once at startup via `PUNK_SECRETS_URL` (`http://10.0.2.100/...` on QEMU or `http://169.254.169.254/...` via Firecracker MMDS v2).
