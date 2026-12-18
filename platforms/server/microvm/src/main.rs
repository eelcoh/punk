//! `punk-microvm`: the OCI runtime that containerd's runc shim runs as its `BinaryName` for
//! punk's `punk` RuntimeClass (ADR 0020, amendment "one runtime in the app binary").
//!
//! Every punk server binary carries the same runtime (`punk_server::microvm`); this one has no
//! app, so the node's root-run trusted base is only the runtime.

use std::process::ExitCode;

fn main() -> ExitCode {
    #[cfg(target_os = "linux")]
    if let Some(status) = ambit_roc_microvm::runtime::dispatch() {
        return ExitCode::from(u8::try_from(status).unwrap_or(1));
    }
    eprintln!(
        "punk-microvm: the OCI runtime for punk server images under Firecracker (Linux only).\n\
         containerd's runc shim calls it as its BinaryName, with runc's commands \
         (create, start, state, kill, delete). Runtime contract versions: {:?}.",
        ambit_roc_microvm::contract::SUPPORTED
    );
    ExitCode::from(2)
}
