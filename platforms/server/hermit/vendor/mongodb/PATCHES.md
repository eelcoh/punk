# MongoDB Rust driver 3.10.2

The source is from the crates.io release, corresponding to upstream
commit [2bde36d](https://github.com/mongodb/mongo-rust-driver/tree/2bde36dba3e8ea75dd3a60dda0321816a7f916ce/driver).

- `Cargo.toml` enables `tokio/process` through `in-use-encryption`.
  Launching `mongocryptd` needs processes. Hermit has no process API.
- `src/runtime/stream.rs` skips TCP keepalive on Hermit. Hermit's socket
  API rejects the option, which otherwise causes Mongo connections to fail.

Dependabot does not update the vendored driver. Bump it manually,
reapply any patch still needed and run
the Hermit Mongo replica-set test in QEMU. Remove the patches when an
upstream release supports the equivalent behavior.

Upstream issues have yet to be filed for either patch.
