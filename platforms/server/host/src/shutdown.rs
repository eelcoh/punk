//! Graceful shutdown signal handling for native Unix servers (`SIGTERM` -> drain).
//!
//! Call [`on_sigterm`] near the start of `main` before spawning worker threads so every thread
//! inherits the blocked `SIGTERM` mask required by `sigwait`.

/// Blocks `SIGTERM` on the calling thread (and threads spawned after this call) and spawns a
/// dedicated waiter thread that invokes `on_signal` synchronously when `SIGTERM` arrives.
///
/// Using `sigwait` instead of a signal handler avoids async-signal-safety restrictions, so
/// `on_signal` may call `ambit_server_native::Shutdown::trigger` directly.
#[cfg(unix)]
pub fn on_sigterm(on_signal: impl FnOnce() + Send + 'static) -> std::io::Result<()> {
    // SAFETY: `sigset_t` is a plain C struct initialized immediately by `sigemptyset`.
    let mut set: libc::sigset_t = unsafe { std::mem::zeroed() };
    // SAFETY: `set` points to valid writable storage; `pthread_sigmask` updates this thread's
    // signal mask with `SIG_BLOCK` and null oldset.
    unsafe {
        if libc::sigemptyset(&mut set) != 0 {
            return Err(std::io::Error::last_os_error());
        }
        if libc::sigaddset(&mut set, libc::SIGTERM) != 0 {
            return Err(std::io::Error::last_os_error());
        }
        let rc = libc::pthread_sigmask(libc::SIG_BLOCK, &set, std::ptr::null_mut());
        if rc != 0 {
            return Err(std::io::Error::from_raw_os_error(rc));
        }
    }
    std::thread::Builder::new()
        .name("sigterm".into())
        .spawn(move || {
            let mut sig: libc::c_int = 0;
            loop {
                // SAFETY: `set` and `sig` are valid stack locals; `SIGTERM` is blocked in the
                // process mask inherited from the caller.
                let rc = unsafe { libc::sigwait(&set, &mut sig) };
                if rc == 0 && sig == libc::SIGTERM {
                    tracing::info!("received SIGTERM, shutting down gracefully");
                    on_signal();
                    return;
                }
                if rc != 0 && rc != libc::EINTR {
                    tracing::warn!(error = rc, "sigwait failed");
                    return;
                }
            }
        })?;
    Ok(())
}

/// No-op on non-Unix targets (such as Hermit, which uses the microVM shutdown channel instead).
#[cfg(not(unix))]
pub fn on_sigterm(_on_signal: impl FnOnce() + Send + 'static) -> std::io::Result<()> {
    Ok(())
}
