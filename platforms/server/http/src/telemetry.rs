//! ADR 0031 OTLP transport, reusing this crate's validated IP/TLS/framing path.
//! Startup inputs are deployment settings, never request-derived data. No env
//! access or logging; headers and endpoint paths have no Debug representation.
use super::*;
use punk_server::capabilities::Json;
use punk_server_telemetry::{MAX_PAYLOAD_BYTES, ServerAddress};
use punk_server_telemetry_runtime::{EXPORT_TIMEOUT, SendFailed, Signal, Transport};
use std::fmt;

const MAX_ENDPOINT_BYTES: usize = 2048;
const MAX_HEADERS_BYTES: usize = 8192;
const MAX_HEADERS: usize = 32;
const MAX_ADDRESSES: usize = 16;
const MAX_RESPONSE_BYTES: usize = 64 * 1024;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ConfigError {
    Endpoint,
    Headers,
    Blocked,
    Plaintext,
    Resolution,
    Timeout,
}
impl fmt::Display for ConfigError {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        out.write_str(match self {
            Self::Endpoint => "invalid telemetry endpoint",
            Self::Headers => "invalid telemetry authentication headers",
            Self::Blocked => "telemetry endpoint address is blocked",
            Self::Plaintext => "HTTP telemetry requires an opted-in private or loopback endpoint",
            Self::Resolution => "telemetry endpoint resolution failed",
            Self::Timeout => "telemetry endpoint resolution timed out",
        })
    }
}
impl std::error::Error for ConfigError {}

/// Validated once at startup and pinned until process restart. Runtime sends
/// never re-resolve DNS, and grant only this origin's TCP port after startup.
/// No Debug/Display or header/URL accessor can reveal authentication values.
pub struct OtlpTransport {
    client: Client,
    origin: Origin,
    base: String,
    addresses: Vec<SocketAddr>,
    headers: Vec<(String, String)>,
    address_label: ServerAddress,
}

impl OtlpTransport {
    pub fn new(endpoint: &str, headers: &str, allow_private: bool) -> Result<Self, ConfigError> {
        let parsed = endpoint_url(endpoint)?;
        let headers = authentication_headers(headers)?;
        let client = Client::new(&[&parsed.origin.canonical()])
            .map_err(|_| ConfigError::Endpoint)?
            .allow_private_ips(allow_private)
            .with_max_response_bytes(MAX_RESPONSE_BYTES);
        let addresses = client
            .resolve_and_validate_limited(
                &parsed.origin,
                Instant::now() + EXPORT_TIMEOUT,
                MAX_ADDRESSES,
            )
            .map_err(|e| match e.code.as_str() {
                "timeout" => ConfigError::Timeout,
                "ssrf" => ConfigError::Blocked,
                _ => ConfigError::Resolution,
            })?;
        Self::authorized(client, parsed, addresses, headers, allow_private)
    }

    fn authorized(
        client: Client,
        parsed: punk_server::ParsedUrl,
        addresses: Vec<SocketAddr>,
        headers: Vec<(String, String)>,
        allow_private: bool,
    ) -> Result<Self, ConfigError> {
        if addresses.is_empty() || addresses.len() > MAX_ADDRESSES {
            return Err(ConfigError::Resolution);
        }
        for addr in &addresses {
            if addr.port() != parsed.origin.port {
                return Err(ConfigError::Endpoint);
            }
            address_policy(parsed.origin.scheme, addr.ip(), allow_private)?;
        }
        // Preserve the resolver's preference while removing nonadjacent duplicates.
        let mut unique_addresses = Vec::with_capacity(addresses.len());
        for address in addresses {
            if !unique_addresses.contains(&address) {
                unique_addresses.push(address);
            }
        }
        let address_label =
            ServerAddress::new(&parsed.origin.host).map_err(|_| ConfigError::Endpoint)?;
        let mut base = parsed.target;
        if !base.ends_with('/') {
            base.push('/');
        }
        // Telemetry has its own sequential exporter, independent of the app's
        // eight-exchange pool. One stuck export must not spawn more helpers.
        #[cfg(target_os = "hermit")]
        let client = Client {
            exchanges: super::hermit_deadline::Pool::new(1),
            ..client
        };
        Ok(Self {
            client,
            origin: parsed.origin,
            base,
            addresses: unique_addresses,
            headers,
            address_label,
        })
    }

    /// Taken from the parsed, authorized origin (never raw endpoint config).
    pub fn server_address(&self) -> &ServerAddress {
        &self.address_label
    }
    pub fn port(&self) -> u16 {
        self.origin.port
    }
}

impl Transport for OtlpTransport {
    fn send(&mut self, signal: Signal, json: &str, deadline: Instant) -> Result<(), SendFailed> {
        if json.len() > MAX_PAYLOAD_BYTES || remaining_timeout(deadline).is_err() {
            return Err(SendFailed);
        }
        // Bound even a caller-supplied deadline longer than the worker budget.
        let deadline = deadline.min(Instant::now() + EXPORT_TIMEOUT);
        let mut headers = Vec::with_capacity(self.headers.len() + 2);
        headers.push(("Content-Type".into(), "application/json".into()));
        headers.push(("User-Agent".into(), "punk-otlp-rust/0.1.0".into()));
        headers.extend_from_slice(&self.headers);
        let request = OutboundRequest {
            method: "POST".into(),
            url: String::new(),
            headers,
            body: json.as_bytes().to_vec(),
        };
        let target = format!("{}{}", self.base, signal.path().trim_start_matches('/'));
        // exchange has absolute-deadline connect/TLS/read/write and bounded
        // response framing. It does not instrument the app's HttpClient path,
        // so exporting never creates recursive telemetry about its own sends.
        let response = self
            .client
            .exchange(
                &request,
                &self.origin,
                &target,
                &[],
                &self.addresses,
                deadline,
            )
            .map_err(|_| SendFailed)?;
        // Includes 3xx: no redirect is ever followed and no raw response/body
        // is exposed through the failure type, even if a collector echoes keys.
        if response.status != 200 {
            return Err(SendFailed);
        }
        response_success(signal, &response.body)
    }
}

#[cfg(not(target_os = "hermit"))]
impl Grants for OtlpTransport {
    fn grants(&self) -> Vec<Grant> {
        vec![Grant::Connect(self.origin.port)]
    }
}

fn endpoint_url(raw: &str) -> Result<punk_server::ParsedUrl, ConfigError> {
    if raw.is_empty() || raw.len() > MAX_ENDPOINT_BYTES || raw.contains(['?', '#', '\\']) {
        return Err(ConfigError::Endpoint);
    }
    let parsed = parse_url(raw).map_err(|_| ConfigError::Endpoint)?;
    if parsed.origin.host.len() > 253
        || (parsed.origin.is_ipv6 && parsed.origin.host.parse::<IpAddr>().is_err())
    {
        return Err(ConfigError::Endpoint);
    }
    Ok(parsed)
}

fn private_or_loopback(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(ip) => ip.is_private() || ip.is_loopback(),
        IpAddr::V6(ip) => {
            if let Some(v4) = ip.to_ipv4_mapped().or_else(|| nat64_well_known_v4(ip)) {
                return private_or_loopback(IpAddr::V4(v4));
            }
            ip.is_loopback() || ip.segments()[0] & 0xfe00 == 0xfc00
        }
    }
}
fn address_policy(scheme: Scheme, ip: IpAddr, allow_private: bool) -> Result<(), ConfigError> {
    if is_always_blocked_ip(ip) {
        return Err(ConfigError::Blocked);
    }
    let private = private_or_loopback(ip);
    if is_blocked_ip(ip) && !(private && allow_private) {
        return Err(ConfigError::Blocked);
    }
    if scheme == Scheme::Http && !(private && allow_private) {
        return Err(ConfigError::Plaintext);
    }
    Ok(())
}

fn authentication_headers(raw: &str) -> Result<Vec<(String, String)>, ConfigError> {
    if raw.len() > MAX_HEADERS_BYTES
        || !raw.is_ascii()
        || raw.contains(';')
        || raw.bytes().any(|b| b < 0x20 || b == 0x7f)
    {
        return Err(ConfigError::Headers);
    }
    if raw.is_empty() {
        return Ok(Vec::new());
    }
    let mut result: Vec<(String, String)> = Vec::new();
    for pair in raw.split(',') {
        if result.len() == MAX_HEADERS {
            return Err(ConfigError::Headers);
        }
        let (key, value) = pair.trim().split_once('=').ok_or(ConfigError::Headers)?;
        let name = percent_decode(key.trim())?.to_ascii_lowercase();
        let value = percent_decode(value.trim())?;
        if name.is_empty()
            || name.len() > 128
            || !name.bytes().all(is_tchar)
            || value.len() > 4096
            || !value.bytes().all(|b| (0x20..=0x7e).contains(&b))
            || result.iter().any(|(old, _)| old == &name)
            || matches!(
                name.as_str(),
                "host"
                    | "content-length"
                    | "transfer-encoding"
                    | "connection"
                    | "content-type"
                    | "content-encoding"
                    | "user-agent"
                    | "expect"
                    | "upgrade"
                    | "te"
                    | "trailer"
                    | "proxy-connection"
                    | "keep-alive"
                    | "baggage"
                    | "tracestate"
                    | "traceparent"
            )
        {
            return Err(ConfigError::Headers);
        }
        result.push((name, value));
    }
    Ok(result)
}
fn percent_decode(raw: &str) -> Result<String, ConfigError> {
    let mut result = Vec::with_capacity(raw.len());
    let mut bytes = raw.bytes();
    while let Some(b) = bytes.next() {
        if b == b'%' {
            let a = bytes
                .next()
                .and_then(|b| (b as char).to_digit(16))
                .ok_or(ConfigError::Headers)?;
            let b = bytes
                .next()
                .and_then(|b| (b as char).to_digit(16))
                .ok_or(ConfigError::Headers)?;
            result.push((a * 16 + b) as u8);
        } else {
            result.push(b);
        }
    }
    String::from_utf8(result).map_err(|_| ConfigError::Headers)
}

fn response_success(signal: Signal, body: &[u8]) -> Result<(), SendFailed> {
    if body.is_empty() {
        return Ok(());
    }
    let text = std::str::from_utf8(body).map_err(|_| SendFailed)?;
    // The existing config JSON parser is recursive. Bound nesting before it
    // sees untrusted response JSON; OTLP success responses only need depth 2.
    let mut depth = 0u8;
    let mut quoted = false;
    let mut escaped = false;
    for b in body {
        if quoted {
            if escaped {
                escaped = false;
            } else if *b == b'\\' {
                escaped = true;
            } else if *b == b'"' {
                quoted = false;
            }
        } else {
            match b {
                b'"' => quoted = true,
                b'{' | b'[' => {
                    depth = depth.checked_add(1).ok_or(SendFailed)?;
                    if depth > 8 {
                        return Err(SendFailed);
                    }
                }
                b'}' | b']' => depth = depth.checked_sub(1).ok_or(SendFailed)?,
                _ => {}
            }
        }
    }
    let value = Json::parse(text).map_err(|_| SendFailed)?;
    if !matches!(value, Json::Object(_)) {
        return Err(SendFailed);
    }
    if let Some(partial) = value.get("partialSuccess") {
        if !matches!(partial, Json::Object(_)) {
            return Err(SendFailed);
        }
        let name = match signal {
            Signal::Traces => "rejectedSpans",
            Signal::Metrics => "rejectedDataPoints",
        };
        if let Some(rejected) = partial.get(name) {
            let count = match rejected {
                Json::String(s) | Json::Number(s) => s.parse::<u64>().map_err(|_| SendFailed)?,
                _ => return Err(SendFailed),
            };
            if count != 0 {
                return Err(SendFailed);
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests;
