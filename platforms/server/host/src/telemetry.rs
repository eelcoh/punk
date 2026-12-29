//! Host-owned ADR 0031 subscriber and exporter lifetime. No environment reads,
//! endpoint resolution or HTTP dependency: the caller supplies startup sources
//! and an authorized transport. Generated entry points must skip ambit's logger
//! when using this module, and apply their egress lockdown before install.
#![forbid(unsafe_code)]

pub(crate) mod ingress;

use crate::telemetry_config::{self, Config, ParentMode};
use punk_server_telemetry::ServiceName;
use punk_server_telemetry_runtime::{Exporter, Prepared as PreparedExporter};
use std::fmt;
use tracing_subscriber::{fmt::MakeWriter, util::SubscriberInitExt};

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
}
impl fmt::Display for Error {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        out.write_str(match self {
            Self::ReservedSetting => "host telemetry settings cannot be application settings",
            Self::Authorization => "telemetry endpoint authorization failed",
            Self::ServiceName => "invalid telemetry service name",
            Self::Subscriber => "telemetry subscriber could not be installed",
            Self::Worker => "telemetry worker could not start",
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
    /// Call AFTER applying the configured collector's egress grant. Installs
    /// the exact typed Registry/fmt/export stack, then starts the worker. Set
    /// ansi=false on Hermit. A missing endpoint still installs the fmt logger,
    /// with a disabled recorder and no worker. Never call ambit's init_tracing.
    pub fn install(self, ansi: bool) -> Result<Runtime, Error> {
        self.install_with(std::io::stderr, ansi)
    }
    fn install_with<W>(self, writer: W, ansi: bool) -> Result<Runtime, Error>
    where
        W: for<'a> MakeWriter<'a> + Send + Sync + 'static,
    {
        let parts = self.parts();
        parts
            .telemetry
            .subscriber(writer, ansi)
            .try_init()
            .map_err(|_| Error::Subscriber)?;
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
