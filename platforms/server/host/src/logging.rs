//! Host logging policy. Deployment wiring supplies settings and terminal state.
pub use punk_server_telemetry_tracing::LogFormat;
use tracing_subscriber::util::SubscriberInitExt;

pub fn validate_app_settings(names: &[&str]) -> Result<(), &'static str> {
    if names.contains(&"LOG_FORMAT") {
        return Err("LOG_FORMAT is a host setting, not an application setting");
    }
    Ok(())
}

/// Install logs without starting an exporter or creating trace IDs.
pub fn init(format: LogFormat, ansi: bool) -> Result<(), &'static str> {
    punk_server_telemetry_tracing::subscriber(std::io::stdout, ansi, format)
        .try_init()
        .map_err(|_| "host log subscriber could not be installed")
}

#[cfg(test)]
mod tests;
