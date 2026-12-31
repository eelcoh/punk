//! Host deployment telemetry, separate from application settings and grants.

pub fn validate_app_settings(names: &[&str]) -> Result<(), &'static str> {
    use punk_server::telemetry_config::{HEADERS, SETTING_NAMES};
    punk_server::logging::validate_app_settings(names)?;
    if names
        .iter()
        .any(|key| SETTING_NAMES.contains(key) || *key == HEADERS)
    {
        return Err("host telemetry settings cannot be application settings");
    }
    #[cfg(not(feature = "otel"))]
    if declared()? {
        return Err(
            "telemetry is declared but this host lacks its Cargo feature: build with punk build",
        );
    }
    Ok(())
}

fn declared() -> Result<bool, &'static str> {
    use punk_server::capabilities::Json;
    let root =
        Json::parse(memberships::CAPABILITIES).map_err(|_| "invalid host capability record")?;
    let enabled = match root.get("telemetry") {
        None => false,
        Some(Json::String(value)) if value == "otlp" => true,
        Some(_) => return Err("invalid host telemetry declaration"),
    };
    if let Some(selected) = option_env!("PUNK_TELEMETRY_OTLP") {
        if enabled != (selected == "true") {
            return Err("stale telemetry capability record: run punk check --schema");
        }
    }
    Ok(enabled)
}

#[cfg(feature = "otel")]
fn lookup(name: &str) -> Option<Result<String, ()>> {
    match std::env::var(name) {
        Ok(value) => Some(Ok(value)),
        Err(std::env::VarError::NotPresent) => None,
        Err(std::env::VarError::NotUnicode(_)) => Some(Err(())),
    }
}

#[cfg(feature = "otel")]
fn prepare(
    source: impl Fn(&str) -> Option<Result<String, ()>>,
    headers: impl FnOnce() -> Option<Result<String, ()>>,
) -> Result<
    punk_server::telemetry::Prepared<punk_server_http::telemetry::OtlpTransport>,
    Box<dyn std::error::Error>,
> {
    let config = if declared()? {
        punk_server::telemetry_config::Config::from_sources(
            option_env!("PUNK_APP_NAME").unwrap_or(env!("CARGO_PKG_NAME")),
            source,
            headers,
        )?
    } else {
        None
    };
    Ok(punk_server::telemetry::prepare(
        config,
        memberships::SETTINGS,
        punk_server_http::telemetry::OtlpTransport::new,
    )?)
}

#[cfg(all(feature = "otel", not(target_os = "hermit")))]
pub fn native() -> Result<
    punk_server::telemetry::Prepared<punk_server_http::telemetry::OtlpTransport>,
    Box<dyn std::error::Error>,
> {
    prepare(lookup, || lookup(punk_server::telemetry_config::HEADERS))
}

#[cfg(all(feature = "otel", target_os = "hermit"))]
pub fn hermit(
    secrets: &punk_server::hermit_secrets::HermitSecrets,
) -> Result<
    punk_server::telemetry::Prepared<punk_server_http::telemetry::OtlpTransport>,
    Box<dyn std::error::Error>,
> {
    prepare(
        |name| {
            secrets
                .get(name)
                .map(|value| Ok(value.to_owned()))
                .or_else(|| lookup(name))
        },
        || {
            secrets
                .get(punk_server::telemetry_config::HEADERS)
                .map(|value| Ok(value.to_owned()))
        },
    )
}

#[cfg(feature = "otel")]
pub fn activate(
    owner: &punk_server::telemetry::Owner,
    installed: punk_server::telemetry::Installed<punk_server_http::telemetry::OtlpTransport>,
    app: punk_server::App,
) -> Result<Option<punk_server::App>, punk_server::telemetry::Error> {
    match owner.start(installed, |runtime| app.with_telemetry(runtime)) {
        Ok(app) => Ok(Some(app)),
        // A post-drain callback may close ownership while startup is pending.
        Err(punk_server::telemetry::Error::Stopped) => Ok(None),
        Err(error) => Err(error),
    }
}

// Read deployment settings before lockdown; the library formatter does no env I/O.
#[cfg(not(target_os = "hermit"))]
pub fn log_format() -> Result<punk_server::logging::LogFormat, &'static str> {
    match std::env::var("LOG_FORMAT") {
        Ok(value) => punk_server::logging::LogFormat::parse(Some(&value)),
        Err(std::env::VarError::NotPresent) => punk_server::logging::LogFormat::parse(None),
        Err(std::env::VarError::NotUnicode(_)) => Err("LOG_FORMAT must be plain or json"),
    }
}

#[cfg(not(target_os = "hermit"))]
pub fn log_ansi() -> bool {
    use std::io::IsTerminal;
    std::io::stdout().is_terminal() && std::env::var_os("NO_COLOR").is_none()
}

#[cfg(all(not(feature = "otel"), not(target_os = "hermit")))]
pub fn init_logging() -> Result<(), &'static str> {
    punk_server::logging::init(log_format()?, log_ansi())
}

#[cfg(not(target_os = "hermit"))]
pub fn apply_lockdown(lockdown: ambit_lockdown::Lockdown) -> Result<(), ambit_lockdown::LockError> {
    if let Some(warning) = lockdown.apply()?.warning() {
        tracing::warn!("memberships: {warning}");
    }
    Ok(())
}
