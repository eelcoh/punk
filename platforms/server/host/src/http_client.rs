//! Outbound HTTP capability for punk's server platform (ADR 0005, #104).
//!
//! The host crate defines the [`HttpClient`] trait, its request/response/error types, and strict
//! origin/URL parsing. The default [`NoHttpClient`] refuses every call with `code = "not_allowed"`,
//! so servers that do not declare `[capabilities.http]` carry no TLS or HTTP client code.
//!
//! Real outbound requests are provided by the separate `punk-server-http` crate; tests and
//! simulations use [`SimHttpClient`].

use std::collections::HashMap;
use std::fmt;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

/// An outbound HTTP request initiated by the punk app (`Platform.HttpClient`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OutboundRequest {
    pub method: String,
    pub url: String,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

/// An outbound HTTP response returned to the punk app (`Http.Response`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OutboundResponse {
    pub status: u16,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

/// Why an outbound HTTP request failed (`HttpClient.HttpErr`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HttpError {
    pub code: String,
    pub message: String,
}

impl HttpError {
    pub fn new(code: impl Into<String>, message: impl Into<String>) -> Self {
        Self {
            code: code.into(),
            message: message.into(),
        }
    }
}

impl fmt::Display for HttpError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.code, self.message)
    }
}

impl std::error::Error for HttpError {}

/// The outbound HTTP capability: sends one request and returns its response or an [`HttpError`].
pub trait HttpClient: Send + Sync + 'static {
    fn send(&self, request: &OutboundRequest) -> Result<OutboundResponse, HttpError>;
}

impl<C: HttpClient> HttpClient for Arc<C> {
    fn send(&self, request: &OutboundRequest) -> Result<OutboundResponse, HttpError> {
        (**self).send(request)
    }
}

/// Default client when an app has no outbound HTTP configured: refuses every request.
pub struct NoHttpClient;

impl HttpClient for NoHttpClient {
    fn send(&self, _request: &OutboundRequest) -> Result<OutboundResponse, HttpError> {
        Err(HttpError::new(
            "not_allowed",
            "no outbound HTTP client is configured for this app",
        ))
    }
}

/// Allowed URL scheme for outbound HTTP.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Scheme {
    Http,
    Https,
}

impl Scheme {
    pub fn default_port(self) -> u16 {
        match self {
            Scheme::Http => 80,
            Scheme::Https => 443,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Scheme::Http => "http",
            Scheme::Https => "https",
        }
    }
}

/// A canonicalized HTTP origin (`scheme://host[:port]`).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Origin {
    pub scheme: Scheme,
    /// Lowercased hostname or IP literal (for IPv6, without surrounding brackets).
    pub host: String,
    pub port: u16,
    /// True when `host` is an IPv6 literal (must be bracketed in `Host` headers / URLs).
    pub is_ipv6: bool,
}

impl Origin {
    /// Canonical string form matching `src/punk/capabilities.zig` (`normalizeOrigin`).
    pub fn canonical(&self) -> String {
        let host = if self.is_ipv6 {
            format!("[{}]", self.host)
        } else {
            self.host.clone()
        };
        if self.port == self.scheme.default_port() {
            format!("{}://{host}", self.scheme.as_str())
        } else {
            format!("{}://{host}:{}", self.scheme.as_str(), self.port)
        }
    }

    /// Value of the HTTP/1.1 `Host` header.
    pub fn host_header(&self) -> String {
        let host = if self.is_ipv6 {
            format!("[{}]", self.host)
        } else {
            self.host.clone()
        };
        if self.port == self.scheme.default_port() {
            host
        } else {
            format!("{host}:{}", self.port)
        }
    }
}

/// A strictly parsed outbound HTTP URL.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedUrl {
    pub origin: Origin,
    /// Request target sent in the HTTP/1.1 request line (starts with `/`, includes `?query` if any;
    /// fragments `#...` are stripped).
    pub target: String,
}

/// Parses an exact origin (`scheme://host[:port]`) with no path, query, fragment, userinfo,
/// wildcard, or control characters.
pub fn parse_origin(raw: &str) -> Result<Origin, HttpError> {
    if raw.bytes().any(|b| b <= 0x20 || b >= 0x7f) {
        return Err(HttpError::new(
            "invalid_request",
            format!("origin contains whitespace or control characters: {raw:?}"),
        ));
    }
    let Some((raw_scheme, authority)) = raw.split_once("://") else {
        return Err(HttpError::new(
            "invalid_request",
            format!("origin must start with https:// or http://: {raw:?}"),
        ));
    };
    let scheme = if raw_scheme.eq_ignore_ascii_case("https") {
        Scheme::Https
    } else if raw_scheme.eq_ignore_ascii_case("http") {
        Scheme::Http
    } else {
        return Err(HttpError::new(
            "invalid_request",
            format!("unsupported scheme in origin {raw:?}: only http and https are allowed"),
        ));
    };
    if authority.is_empty()
        || authority
            .bytes()
            .any(|b| matches!(b, b'/' | b'?' | b'#' | b'@' | b'*' | b'\\'))
    {
        return Err(HttpError::new(
            "invalid_request",
            format!("origin must contain only host and optional port: {raw:?}"),
        ));
    }

    let (host, port_opt, is_ipv6) = if let Some(rest) = authority.strip_prefix('[') {
        let Some((inner, after)) = rest.split_once(']') else {
            return Err(HttpError::new(
                "invalid_request",
                format!("unclosed IPv6 literal in origin {raw:?}"),
            ));
        };
        if inner.is_empty()
            || !inner
                .bytes()
                .all(|b| b.is_ascii_hexdigit() || b == b':' || b == b'.')
        {
            return Err(HttpError::new(
                "invalid_request",
                format!("invalid IPv6 literal in origin {raw:?}"),
            ));
        }
        let port_opt = if after.is_empty() {
            None
        } else if let Some(p) = after.strip_prefix(':') {
            Some(parse_port(p, raw)?)
        } else {
            return Err(HttpError::new(
                "invalid_request",
                format!("unexpected text after IPv6 literal in origin {raw:?}"),
            ));
        };
        (inner.to_ascii_lowercase(), port_opt, true)
    } else {
        let (h, port_opt) = match authority.split_once(':') {
            Some((h, p)) => (h, Some(parse_port(p, raw)?)),
            None => (authority, None),
        };
        if h.is_empty()
            || h.starts_with('.')
            || h.starts_with('-')
            || h.ends_with('.')
            || h.ends_with('-')
            || h.contains("..")
            || !h
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'.')
        {
            return Err(HttpError::new(
                "invalid_request",
                format!("invalid host in origin {raw:?}"),
            ));
        }
        (h.to_ascii_lowercase(), port_opt, false)
    };

    Ok(Origin {
        scheme,
        host,
        port: port_opt.unwrap_or_else(|| scheme.default_port()),
        is_ipv6,
    })
}

fn parse_port(raw_port: &str, full: &str) -> Result<u16, HttpError> {
    if raw_port.is_empty()
        || raw_port.len() > 5
        || raw_port.starts_with('0')
        || !raw_port.bytes().all(|b| b.is_ascii_digit())
    {
        return Err(HttpError::new(
            "invalid_request",
            format!("invalid port in {full:?}"),
        ));
    }
    let port: u16 = raw_port
        .parse()
        .map_err(|_| HttpError::new("invalid_request", format!("invalid port in {full:?}")))?;
    if port == 0 {
        return Err(HttpError::new(
            "invalid_request",
            format!("port 0 is not allowed in {full:?}"),
        ));
    }
    Ok(port)
}

/// Parses a full outbound HTTP/HTTPS URL into its canonical [`Origin`] and HTTP/1.1 request target.
/// Rejects control characters, whitespace, userinfo (`@`), and non-HTTP schemes.
pub fn parse_url(raw: &str) -> Result<ParsedUrl, HttpError> {
    if raw.bytes().any(|b| b <= 0x20 || b >= 0x7f) {
        return Err(HttpError::new(
            "invalid_request",
            "URL contains whitespace or control characters",
        ));
    }
    let Some(scheme_end) = raw.find("://") else {
        return Err(HttpError::new(
            "invalid_request",
            format!("URL must start with https:// or http://: {raw:?}"),
        ));
    };
    let auth_start = scheme_end + 3;
    let tail = &raw[auth_start..];
    let split_at = tail.find(['/', '?', '#']).unwrap_or(tail.len());
    let origin = parse_origin(&raw[..auth_start + split_at])?;
    let rest = &tail[split_at..];
    // Strip any `#fragment` (never sent on the wire).
    let without_fragment = rest.split_once('#').map_or(rest, |(before, _)| before);
    let target = if without_fragment.is_empty() {
        "/".to_owned()
    } else if without_fragment.starts_with('?') {
        format!("/{without_fragment}")
    } else {
        without_fragment.to_owned()
    };
    Ok(ParsedUrl { origin, target })
}

/// Deterministic simulated outbound HTTP client used in `expect!` tests and `Sim` simulations.
///
/// Stubs are keyed by `(UPPERCASE_METHOD, exact_url)`. Calling an unstubbed URL returns
/// `Err(HttpError { code: "not_allowed", .. })`; setting `down` returns `code = "network"`.
#[derive(Clone, Default)]
pub struct SimHttpClient {
    replies: Arc<Mutex<HashMap<(String, String), OutboundResponse>>>,
    down: Arc<AtomicBool>,
}

impl SimHttpClient {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn set_down(&self, down: bool) {
        self.down.store(down, Ordering::SeqCst);
    }

    pub fn set_reply(&self, method: &str, url: &str, response: OutboundResponse) {
        let mut map = self.replies.lock().unwrap_or_else(|e| e.into_inner());
        map.insert((method.to_ascii_uppercase(), url.to_owned()), response);
    }
}

impl HttpClient for SimHttpClient {
    fn send(&self, request: &OutboundRequest) -> Result<OutboundResponse, HttpError> {
        if self.down.load(Ordering::SeqCst) {
            return Err(HttpError::new(
                "network",
                "the outbound HTTP client is down (Sim.down! HttpClient)",
            ));
        }
        // Validate URL format in Sim too so malformed URLs fail identically to production.
        let _ = parse_url(&request.url)?;
        let map = self.replies.lock().unwrap_or_else(|e| e.into_inner());
        let key = (request.method.to_ascii_uppercase(), request.url.clone());
        map.get(&key).cloned().ok_or_else(|| {
            HttpError::new(
                "not_allowed",
                format!(
                    "no simulated HTTP reply registered for {} {} (register one with Sim.httpReply!)",
                    key.0, key.1
                ),
            )
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn origin_and_url_parsing_normalizes_and_rejects_bad_inputs() {
        let o = parse_origin("HTTPS://API.Example.COM:443").unwrap();
        assert_eq!(o.canonical(), "https://api.example.com");
        assert_eq!(o.host_header(), "api.example.com");

        let custom = parse_origin("https://hooks.example.com:8443").unwrap();
        assert_eq!(custom.canonical(), "https://hooks.example.com:8443");
        assert_eq!(custom.host_header(), "hooks.example.com:8443");

        let u = parse_url("https://api.example.com/v1/items?a=1#frag").unwrap();
        assert_eq!(u.origin.canonical(), "https://api.example.com");
        assert_eq!(u.target, "/v1/items?a=1");

        let q = parse_url("https://api.example.com?x=1").unwrap();
        assert_eq!(q.target, "/?x=1");

        for bad in [
            "ftp://api.example.com",
            "https://*.example.com",
            "https://api.example.com/",
            "https://user:pass@api.example.com",
            "https://api.example.com:0",
            "https://api.example.com\r\nX-Evil: 1",
        ] {
            assert!(parse_origin(bad).is_err(), "expected error for {bad:?}");
        }
    }

    #[test]
    fn sim_http_client_stubs_and_injects_outages() {
        let client = SimHttpClient::new();
        let req = OutboundRequest {
            method: "GET".into(),
            url: "https://api.example.com/health".into(),
            headers: vec![],
            body: vec![],
        };
        assert_eq!(client.send(&req).unwrap_err().code, "not_allowed");

        client.set_reply(
            "GET",
            "https://api.example.com/health",
            OutboundResponse {
                status: 200,
                headers: vec![("content-type".into(), "application/json".into())],
                body: b"{\"ok\":true}".to_vec(),
            },
        );
        let resp = client.send(&req).unwrap();
        assert_eq!(resp.status, 200);
        assert_eq!(resp.body, b"{\"ok\":true}");

        client.set_down(true);
        assert_eq!(client.send(&req).unwrap_err().code, "network");

        client.set_down(false);
        assert_eq!(client.send(&req).unwrap().status, 200);
    }
}
