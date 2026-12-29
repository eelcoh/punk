//! Runs the HTTP server on the native platform or as a Hermit unikernel.

#[cfg(target_os = "hermit")]
mod hermit;

mod telemetry;

#[cfg(target_os = "hermit")]
use hermit::main;

#[cfg(not(target_os = "hermit"))]
mod native;

#[cfg(not(target_os = "hermit"))]
use native::main;
