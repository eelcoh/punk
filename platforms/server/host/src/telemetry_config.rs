//! Host-only ADR 0031 startup settings. Parsing performs no I/O, reads no
//! process environment and exposes nothing through the application's Settings.
//! Actual URL/IP/TLS/header authorization remains the transport's responsibility.

use std::fmt;

pub const ENDPOINT: &str = "OTEL_EXPORTER_OTLP_ENDPOINT";
pub const SERVICE_NAME: &str = "OTEL_SERVICE_NAME";
pub const HEADERS: &str = "OTEL_EXPORTER_OTLP_HEADERS";
pub const PARENT_MODE: &str = "OTEL_TRACEPARENT_MODE";
pub const ALLOW_PRIVATE: &str = "OTEL_ALLOW_PRIVATE_ENDPOINT";
/// Non-secret startup settings. Keep these separate from the app's SETTINGS.
pub const SETTING_NAMES: &[&str] = &[ENDPOINT, SERVICE_NAME, PARENT_MODE, ALLOW_PRIVATE];

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub enum ParentMode {
    #[default]
    Link,
    Continue,
}

/// Fixed categories only: no setting, secret or transport input is echoed.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Error {
    Endpoint,
    ServiceName,
    Headers,
    ParentMode,
    AllowPrivate,
}
impl fmt::Display for Error {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        out.write_str(match self {
            Self::Endpoint => "invalid OTEL_EXPORTER_OTLP_ENDPOINT",
            Self::ServiceName => "invalid OTEL_SERVICE_NAME",
            Self::Headers => "invalid OTEL_EXPORTER_OTLP_HEADERS",
            Self::ParentMode => "OTEL_TRACEPARENT_MODE must be link or continue",
            Self::AllowPrivate => "OTEL_ALLOW_PRIVATE_ENDPOINT must be true or false",
        })
    }
}
impl std::error::Error for Error {}

/// Validated shape/bounds, not a destination authorization. Deliberately no
/// Debug/Display: an endpoint path or authentication setting may be sensitive.
/// Pass the transport inputs directly to its startup constructor; never log them.
pub struct Config {
    endpoint: String,
    service_name: String,
    headers: String,
    parent_mode: ParentMode,
    allow_private: bool,
}
impl Config {
    /// Lookup returns None for absent settings, Err(()) for invalid UTF-8. Native
    /// wiring may supply process env; Hermit must supply HEADERS from its fetched
    /// secret bundle, never env or -append. Neither callback is stored.
    ///
    /// Missing/empty endpoint returns None before reading any other setting or
    /// invoking header_secret. The host must then keep telemetry disabled and
    /// create no resolver, transport, IDs, worker or exporter task.
    pub fn from_sources(
        app_name: &str,
        lookup: impl Fn(&str) -> Option<Result<String, ()>>,
        header_secret: impl FnOnce() -> Option<Result<String, ()>>,
    ) -> Result<Option<Self>, Error> {
        let endpoint = lookup(ENDPOINT).transpose().map_err(|_| Error::Endpoint)?;
        let Some(endpoint) = endpoint.filter(|value| !value.is_empty()) else {
            return Ok(None);
        };
        // Bound before copying/retaining or invoking any network constructor.
        if endpoint.len() > 2048
            || endpoint.bytes().any(|b| b <= 0x20 || b >= 0x7f)
            || endpoint.contains(['?', '#', '\\'])
            || crate::parse_url(&endpoint).is_err()
        {
            return Err(Error::Endpoint);
        }
        let service_name = match lookup(SERVICE_NAME)
            .transpose()
            .map_err(|_| Error::ServiceName)?
            .filter(|value| !value.is_empty())
        {
            Some(value) => value,
            None => {
                if app_name.is_empty() || app_name.len() > 256 {
                    return Err(Error::ServiceName);
                }
                app_name.to_owned()
            }
        };
        if service_name.is_empty() || service_name.len() > 256 {
            return Err(Error::ServiceName);
        }
        let parent_mode = match lookup(PARENT_MODE)
            .transpose()
            .map_err(|_| Error::ParentMode)?
            .as_deref()
        {
            None | Some("link") => ParentMode::Link,
            Some("continue") => ParentMode::Continue,
            _ => return Err(Error::ParentMode),
        };
        let allow_private = match lookup(ALLOW_PRIVATE)
            .transpose()
            .map_err(|_| Error::AllowPrivate)?
            .as_deref()
        {
            None | Some("false") => false,
            Some("true") => true,
            _ => return Err(Error::AllowPrivate),
        };
        let headers = header_secret()
            .transpose()
            .map_err(|_| Error::Headers)?
            .unwrap_or_default();
        if headers.len() > 8192
            || !headers.is_ascii()
            || headers.bytes().any(|b| b < 0x20 || b == 0x7f)
        {
            return Err(Error::Headers);
        }
        Ok(Some(Self {
            endpoint,
            service_name,
            headers,
            parent_mode,
            allow_private,
        }))
    }

    pub fn service_name(&self) -> &str {
        &self.service_name
    }
    pub fn parent_mode(&self) -> ParentMode {
        self.parent_mode
    }

    /// Only startup transport construction receives raw endpoint/auth settings.
    /// The caller must propagate its authorization error and fail startup closed.
    pub fn authorize<T>(&self, constructor: impl FnOnce(&str, &str, bool) -> T) -> T {
        constructor(&self.endpoint, &self.headers, self.allow_private)
    }
}

#[cfg(test)]
mod tests;
