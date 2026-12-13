# Changelog

## Unreleased

### Breaking changes

- **Hermit unikernel secret delivery ([ADR 0026](docs/adr/0026-hermit-secret-channel.md), [#243](https://github.com/eelcoh/punk/issues/243)):** Hermit servers now refuse secrets passed on the kernel command line (`-append` / `boot_args`: `DATABASE_URL`, `DATABASE_OWNER_URL`, `DATABASE_CLIENT_KEY`, `MONGO_URL`, or declared `SETTINGS` keys) and fail closed with no fallback. Use the updated `.punk/host/unikernel.sh` (backed by the new `libexec/punk-secrets` helper) or provide the JSON secret bundle once at startup via `PUNK_SECRETS_URL` (`http://10.0.2.100/...` on QEMU or `http://169.254.169.254/...` via Firecracker MMDS v2).
