//! The microVM runtime and its guest side (ADR 0020, amendment "one runtime in the app
//! binary"), from `ambit-roc-microvm`.
//!
//! - [`exit_if_runtime_call`]: a server's `main` calls it first. When containerd's shim runs the app binary
//!   as its OCI runtime (`BinaryName`), the arguments are a runtime call: it runs it and the
//!   program ends with its status. Otherwise the program goes on as the app. Only Linux has the
//!   runtime; elsewhere it always returns `None`.
//! - [`guest`]: the image's side: [`guest::Draining`] for a graceful stop on the runtime's
//!   shutdown line, and the "secrets loaded" line ([`crate::hermit_secrets::HermitSecrets::load`]
//!   prints it).
//! - [`contract`]: what the two agree on, including the image file `/punk-microvm.json`.

pub use ambit_roc_microvm::{contract, guest};

/// Runs the runtime call in the program's arguments and exits with its status, if they are one;
/// otherwise returns, and the program goes on as the app (see the module docs).
pub fn exit_if_runtime_call() {
    if let Some(status) = dispatch() {
        std::process::exit(status);
    }
}

/// Runs the runtime call in the program's arguments, if they are one, and returns its status.
pub fn dispatch() -> Option<i32> {
    #[cfg(target_os = "linux")]
    {
        ambit_roc_microvm::runtime::dispatch()
    }
    #[cfg(not(target_os = "linux"))]
    {
        None
    }
}
