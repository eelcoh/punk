//! Host-owned ADR 0031 subscriber and exporter lifetime. No environment reads,
//! endpoint resolution or HTTP dependency: the caller supplies startup sources
//! and an authorized transport. Generated entry points must skip ambit's logger
//! when using this module, and apply their egress lockdown before install.
#![forbid(unsafe_code)]

pub(crate) mod ingress;
pub(crate) mod outbound;
pub(crate) mod queries;

use crate::telemetry_config::{self, Config, ParentMode};
use punk_server_telemetry::ServiceName;
use punk_server_telemetry_runtime::{Exporter, Prepared as PreparedExporter};
use std::fmt;
#[cfg(test)]
use tracing_subscriber::fmt::MakeWriter;
use tracing_subscriber::util::SubscriberInitExt;

pub use punk_server_telemetry_runtime::{Recorder, Shutdown, Transport};
pub use punk_server_telemetry_tracing::Telemetry;

/// Fixed categories: never include transport errors, endpoint or auth values.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Error {
    ReservedSetting,
    Authorization,
    ServiceName,
    Subscriber,
    Worker,
    Stopped,
}
impl fmt::Display for Error {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        out.write_str(match self {
            Self::ReservedSetting => "host telemetry settings cannot be application settings",
            Self::Authorization => "telemetry endpoint authorization failed",
            Self::ServiceName => "invalid telemetry service name",
            Self::Subscriber => "telemetry subscriber could not be installed",
            Self::Worker => "telemetry worker could not start",
            Self::Stopped => "telemetry startup already stopped",
        })
    }
}
impl std::error::Error for Error {}

struct Configured<T> {
    service: ServiceName,
    parent_mode: ParentMode,
    transport: T,
}
/// Authorized startup state. Contains no recorder, clock or worker yet.
/// There is deliberately no Debug/Display or raw configuration accessor.
#[must_use = "install the prepared subscriber after applying egress lockdown"]
pub struct Prepared<T: Transport> {
    configured: Option<Configured<T>>,
}

/// Call before reading app settings, even when the endpoint is unset. Auth is
/// fetched separately and is never part of the non-secret SETTING_NAMES list.
pub fn validate_app_settings(names: &[&str]) -> Result<(), Error> {
    if names.iter().any(|name| {
        telemetry_config::SETTING_NAMES.contains(name) || *name == telemetry_config::HEADERS
    }) {
        return Err(Error::ReservedSetting);
    }
    Ok(())
}

/// Validate host/app separation and authorize only a configured endpoint.
/// An absent config skips the constructor and creates no exporter state.
/// The transport must already enforce URL/IP/TLS/header policy; errors are
/// deliberately discarded here so a foreign error cannot leak configuration.
pub fn prepare<T: Transport, E>(
    config: Option<Config>,
    app_settings: &[&str],
    authorize: impl FnOnce(&str, &str, bool) -> Result<T, E>,
) -> Result<Prepared<T>, Error> {
    validate_app_settings(app_settings)?;
    let configured = config
        .map(|config| {
            let service =
                ServiceName::new(config.service_name()).map_err(|_| Error::ServiceName)?;
            let transport = config
                .authorize(authorize)
                .map_err(|_| Error::Authorization)?;
            Ok(Configured {
                service,
                parent_mode: config.parent_mode(),
                transport,
            })
        })
        .transpose()?;
    Ok(Prepared { configured })
}

struct Parts<T: Transport> {
    telemetry: Telemetry,
    recorder: Recorder,
    pending: Option<PreparedExporter<T>>,
    parent_mode: ParentMode,
}
impl<T: Transport> Prepared<T> {
    /// Inspect authorized metadata (for example the collector port) to build
    /// egress grants before install, without an HTTP or lockdown dependency.
    /// A disabled endpoint invokes no inspection callback and adds no grant.
    pub fn inspect_transport<R>(&self, inspect: impl FnOnce(&T) -> R) -> Option<R> {
        self.configured
            .as_ref()
            .map(|config| inspect(&config.transport))
    }

    fn parts(self) -> Parts<T> {
        match self.configured {
            None => Parts {
                telemetry: Telemetry::default(),
                recorder: Recorder::default(),
                pending: None,
                parent_mode: ParentMode::Link,
            },
            Some(config) => {
                let (recorder, pending) = Exporter::prepare(config.service, config.transport);
                Parts {
                    telemetry: Telemetry::new(recorder.clone()),
                    recorder,
                    pending: Some(pending),
                    parent_mode: config.parent_mode,
                }
            }
        }
    }
    /// Install logging before startup work, without starting an exporter thread.
    /// Call Installed::start only after applying the authorized egress grant.
    pub fn install_subscriber(self, ansi: bool) -> Result<Installed<T>, Error> {
        self.install_subscriber_with_format(ansi, crate::logging::LogFormat::Plain)
    }
    /// Logging policy is independent of whether an exporter is configured.
    pub fn install_subscriber_with_format(
        self,
        ansi: bool,
        format: crate::logging::LogFormat,
    ) -> Result<Installed<T>, Error> {
        let parts = self.parts();
        parts
            .telemetry
            .subscriber_with_format(std::io::stdout, ansi, format)
            .try_init()
            .map_err(|_| Error::Subscriber)?;
        Ok(Installed { parts })
    }
    #[cfg(test)]
    fn install_subscriber_with<W>(self, writer: W, ansi: bool) -> Result<Installed<T>, Error>
    where
        W: for<'a> MakeWriter<'a> + Send + Sync + 'static,
    {
        let parts = self.parts();
        parts
            .telemetry
            .subscriber(writer, ansi)
            .try_init()
            .map_err(|_| Error::Subscriber)?;
        Ok(Installed { parts })
    }
    /// Convenience for hosts whose egress lockdown is already applied.
    pub fn install(self, ansi: bool) -> Result<Runtime, Error> {
        self.install_subscriber(ansi)?.start()
    }
    #[cfg(test)]
    fn install_with<W>(self, writer: W, ansi: bool) -> Result<Runtime, Error>
    where
        W: for<'a> MakeWriter<'a> + Send + Sync + 'static,
    {
        self.install_subscriber_with(writer, ansi)?.start()
    }
}

/// Logging is installed, but no exporter worker exists yet.
#[must_use = "start after egress lockdown, or drop to cancel startup"]
pub struct Installed<T: Transport> {
    parts: Parts<T>,
}
impl<T: Transport> Installed<T> {
    pub fn start(self) -> Result<Runtime, Error> {
        let parts = self.parts;
        let exporter = parts
            .pending
            .map(PreparedExporter::start)
            .transpose()
            .map_err(|_| Error::Worker)?;
        Ok(Runtime {
            telemetry: parts.telemetry,
            recorder: parts.recorder,
            exporter,
            parent_mode: parts.parent_mode,
        })
    }
}

/// Transfer the runtime from startup to a post-drain callback exactly once.
/// Closing during startup prevents a later worker from being started. Clones
/// share ownership; subscriber/recorder handles never own this lifetime.
#[derive(Clone, Default)]
pub struct Owner(std::sync::Arc<std::sync::Mutex<OwnerState>>);
#[derive(Default)]
struct OwnerState {
    stopped: bool,
    runtime: Option<Runtime>,
}
impl Owner {
    /// Bind host request handles while publishing runtime ownership atomically
    /// with respect to shutdown. The binding closure must perform no I/O.
    pub fn start<T: Transport, R>(
        &self,
        installed: Installed<T>,
        bind: impl FnOnce(&Runtime) -> R,
    ) -> Result<R, Error> {
        let mut state = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.stopped || state.runtime.is_some() {
            return Err(Error::Stopped);
        }
        let runtime = installed.start()?;
        let bound = bind(&runtime);
        state.runtime = Some(runtime);
        Ok(bound)
    }
    /// Call after accepting stops and handlers drain. Repeated calls are no-ops.
    /// The bounded network flush runs without holding the ownership mutex.
    pub fn shutdown(&self) -> Shutdown {
        let runtime = {
            let mut state = self
                .0
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            state.stopped = true;
            state.runtime.take()
        };
        runtime.map_or(Shutdown::Completed, Runtime::shutdown)
    }
}

/// Keep the owner alive until accepting stops and handlers have drained. A
/// Recorder/Telemetry clone does not own shutdown; the global logger may keep
/// its recorder after shutdown without keeping the exporter worker alive.
#[must_use = "keep the telemetry owner until handlers drain, then shut it down"]
pub struct Runtime {
    telemetry: Telemetry,
    recorder: Recorder,
    exporter: Option<Exporter>,
    parent_mode: ParentMode,
}
impl Runtime {
    pub fn telemetry(&self) -> &Telemetry {
        &self.telemetry
    }
    pub fn recorder(&self) -> &Recorder {
        &self.recorder
    }
    pub fn parent_mode(&self) -> ParentMode {
        self.parent_mode
    }
    /// Hook into the existing serve_with_shutdown callback after handler drain.
    /// Exporter shutdown owns one bounded flush; no additional signal handler.
    pub fn shutdown(self) -> Shutdown {
        self.exporter
            .map_or(Shutdown::Completed, Exporter::shutdown)
    }
}

#[cfg(test)]
mod tests;
#[cfg(test)]
mod verification_tests;
