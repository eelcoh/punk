//! Outbound HTTP capability for punk's server platform (ADR 0005, #104).
//!
//! The host crate defines the [`HttpClient`] trait, its request/response/error types, and strict
//! origin/URL parsing. The default [`NoHttpClient`] refuses every call with `code = "not_allowed"`,
//! so servers that do not declare `[capabilities.http]` carry no TLS or HTTP client code.
//!
//! Real outbound requests are provided by the separate `punk-server-http` crate; tests and
//! simulations use [`SimHttpClient`].

use crate::capabilities::Json;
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

/// A secret header supplied by the app. It carries a setting name and a public prefix.
pub struct SecretHeader {
    pub name: String,
    pub prefix: String,
    pub setting: String,
}

/// A validated secret header with the credential borrowed from the host's startup settings.
pub struct ResolvedSecretHeader<'request, 'settings> {
    pub name: &'request str,
    pub prefix: &'request str,
    pub value: &'settings str,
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

    /// Opt in to receiving credential references with an outbound request.
    fn send_with_secrets<'a>(
        &self,
        request: &OutboundRequest,
        secrets: &[SecretHeader],
        _setting: &dyn Fn(&str) -> Option<&'a str>,
    ) -> Result<OutboundResponse, HttpError> {
        if secrets.is_empty() {
            self.send(request)
        } else {
            Err(HttpError::new(
                "not_allowed",
                "this HTTP client does not send secret headers",
            ))
        }
    }
}

impl<C: HttpClient> HttpClient for Arc<C> {
    fn send(&self, request: &OutboundRequest) -> Result<OutboundResponse, HttpError> {
        (**self).send(request)
    }

    fn send_with_secrets<'a>(
        &self,
        request: &OutboundRequest,
        secrets: &[SecretHeader],
        setting: &dyn Fn(&str) -> Option<&'a str>,
    ) -> Result<OutboundResponse, HttpError> {
        (**self).send_with_secrets(request, secrets, setting)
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

/// Exact HTTPS destinations authorized to receive a named setting.
#[derive(Clone, Default)]
pub struct SecretHeaderGrants(HashMap<String, Vec<Origin>>);

impl SecretHeaderGrants {
    /// Reads the optional per-setting grants and checks them against the client's ordinary
    /// allow-list before accepting the capabilities manifest.
    pub fn from_capabilities_json(json: &str, allowed: &[Origin]) -> Result<Self, HttpError> {
        let doc = Json::parse(json).map_err(|error| HttpError::new("invalid_request", error))?;
        let Some(grants) = doc
            .get("capabilities")
            .and_then(|caps| caps.get("http"))
            .and_then(|http| http.get("secret_origins"))
        else {
            return Ok(Self::default());
        };
        let Json::Object(fields) = grants else {
            return Err(HttpError::new(
                "invalid_request",
                "capabilities.json: HTTP secret_origins must be an object",
            ));
        };
        let mut result = HashMap::new();
        for (setting, destinations) in fields {
            let Json::Array(items) = destinations else {
                return Err(HttpError::new(
                    "invalid_request",
                    "capabilities.json: HTTP secret_origins entries must be lists of origins",
                ));
            };
            let mut origins = Vec::new();
            for item in items {
                let Json::String(raw) = item else {
                    return Err(HttpError::new(
                        "invalid_request",
                        "capabilities.json: HTTP secret origins must be text",
                    ));
                };
                let origin = parse_origin(raw)?;
                if origin.scheme != Scheme::Https || !allowed.contains(&origin) {
                    return Err(HttpError::new(
                        "invalid_request",
                        "capabilities.json: each HTTP secret origin must be an allowed HTTPS origin",
                    ));
                }
                origins.push(origin);
            }
            if setting.is_empty() || result.insert(setting.clone(), origins).is_some() {
                return Err(HttpError::new(
                    "invalid_request",
                    "capabilities.json: HTTP secret settings must have unique nonempty names",
                ));
            }
        }
        Ok(Self(result))
    }

    /// Whether this credential may leave the host for this exact HTTPS origin.
    pub fn permits(&self, setting: &str, origin: &Origin) -> bool {
        self.0
            .get(setting)
            .is_some_and(|destinations| destinations.contains(origin))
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

/// Distributed context belongs to the host, never to app or secret headers.
pub(crate) fn is_trace_header(name: &str) -> bool {
    ["traceparent", "tracestate", "baggage"]
        .iter()
        .any(|reserved| name.eq_ignore_ascii_case(reserved))
}

pub fn is_tchar(b: u8) -> bool {
    b.is_ascii_alphanumeric()
        || matches!(
            b,
            b'!' | b'#'
                | b'$'
                | b'%'
                | b'&'
                | b'\''
                | b'*'
                | b'+'
                | b'-'
                | b'.'
                | b'^'
                | b'_'
                | b'`'
                | b'|'
                | b'~'
        )
}

pub fn validate_headers(headers: &[(String, String)]) -> Result<(), HttpError> {
    for (name, value) in headers {
        validate_header_name(name)?;
        if value.bytes().any(|b| b == b'\r' || b == b'\n' || b == 0) {
            return Err(HttpError::new(
                "invalid_request",
                format!("header {name:?} value contains CR, LF, or NUL"),
            ));
        }
    }
    Ok(())
}

fn validate_header_name(name: &str) -> Result<(), HttpError> {
    if name.is_empty() || !name.bytes().all(is_tchar) {
        return Err(HttpError::new(
            "invalid_request",
            format!("invalid HTTP header name: {name:?}"),
        ));
    }
    if ["host", "content-length", "transfer-encoding", "connection"]
        .iter()
        .any(|managed| name.eq_ignore_ascii_case(managed))
    {
        return Err(HttpError::new(
            "invalid_request",
            format!("header {name:?} is managed by the HTTP client and may not be set directly"),
        ));
    }
    Ok(())
}

fn valid_secret_field_value(value: &str) -> bool {
    value
        .bytes()
        .all(|b| b == b'\t' || (b >= 0x20 && b != 0x7f))
}

/// Resolves the credentials only after the caller authorizes the request origin.
pub fn resolve_secret_headers<'request, 'settings>(
    plain: &[(String, String)],
    secrets: &'request [SecretHeader],
    setting: &dyn Fn(&str) -> Option<&'settings str>,
) -> Result<Vec<ResolvedSecretHeader<'request, 'settings>>, HttpError> {
    for (i, header) in secrets.iter().enumerate() {
        validate_header_name(&header.name)?;
        if !valid_secret_field_value(&header.prefix) {
            return Err(HttpError::new(
                "invalid_request",
                "an outbound secret header prefix contains an invalid byte",
            ));
        }
        let duplicate = plain
            .iter()
            .map(|(name, _)| name)
            .chain(secrets[..i].iter().map(|previous| &previous.name))
            .any(|name| name.eq_ignore_ascii_case(&header.name));
        if duplicate {
            return Err(HttpError::new(
                "invalid_request",
                format!("duplicate HTTP header {:?}", header.name),
            ));
        }
    }
    secrets
        .iter()
        .map(|header| {
            let value = (!header.setting.is_empty())
                .then(|| setting(&header.setting))
                .flatten()
                .filter(|value| !value.is_empty())
                .ok_or_else(|| {
                    HttpError::new(
                        "not_allowed",
                        "an outbound secret header is missing its setting",
                    )
                })?;
            if !valid_secret_field_value(value) {
                return Err(HttpError::new(
                    "invalid_request",
                    "an outbound secret header credential contains an invalid byte",
                ));
            }
            Ok(ResolvedSecretHeader {
                name: &header.name,
                prefix: &header.prefix,
                value,
            })
        })
        .collect()
}

/// Deterministic simulated outbound HTTP client used in `expect!` tests and `Sim` simulations.
///
/// Stubs are keyed by `(UPPERCASE_METHOD, exact_url)`. Calling an unstubbed URL returns
/// `Err(HttpError { code: "not_allowed", .. })`; setting `down` returns `code = "network"`.
/// It remembers every well-formed request, whatever the answer was.
#[derive(Clone, Default)]
pub struct SimHttpClient {
    replies: Arc<Mutex<HashMap<(String, String), SimReply>>>,
    sent: Arc<Mutex<Vec<OutboundRequest>>>,
    down: Arc<AtomicBool>,
}

struct SimReply {
    response: OutboundResponse,
    secret_headers: Vec<String>,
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
        map.insert(
            (method.to_ascii_uppercase(), url.to_owned()),
            SimReply {
                response,
                secret_headers: Vec::new(),
            },
        );
    }

    /// Whether the last stubbed response for this method and URL was sent a named secret field.
    pub fn has_secret_header(&self, method: &str, url: &str, name: &str) -> bool {
        let map = self.replies.lock().unwrap_or_else(|e| e.into_inner());
        map.get(&(method.to_ascii_uppercase(), url.to_owned()))
            .is_some_and(|reply| {
                reply
                    .secret_headers
                    .iter()
                    .any(|header| header.eq_ignore_ascii_case(name))
            })
    }

    /// The requests to this method and exact URL so far, oldest first. A secret field is a header
    /// after the others, with an empty value.
    pub fn sent_to(&self, method: &str, url: &str) -> Vec<OutboundRequest> {
        let sent = self.sent.lock().unwrap_or_else(|e| e.into_inner());
        sent.iter()
            .filter(|request| request.method.eq_ignore_ascii_case(method) && request.url == url)
            .cloned()
            .collect()
    }

    fn remember(&self, request: &OutboundRequest, secrets: &[SecretHeader]) {
        let mut request = request.clone();
        request.headers.extend(
            secrets
                .iter()
                .map(|header| (header.name.clone(), String::new())),
        );
        let mut sent = self.sent.lock().unwrap_or_else(|e| e.into_inner());
        sent.push(request);
    }

    fn reply(
        &self,
        request: &OutboundRequest,
        secrets: &[SecretHeader],
    ) -> Result<OutboundResponse, HttpError> {
        // Validate URL format in Sim too so malformed URLs fail identically to production.
        let _ = parse_url(&request.url)?;
        self.remember(request, secrets);
        if self.down.load(Ordering::SeqCst) {
            return Err(HttpError::new(
                "network",
                "the outbound HTTP client is down (Sim.down! HttpClient)",
            ));
        }
        let mut map = self.replies.lock().unwrap_or_else(|e| e.into_inner());
        let key = (request.method.to_ascii_uppercase(), request.url.clone());
        let reply = map.get_mut(&key).ok_or_else(|| {
            HttpError::new(
                "not_allowed",
                format!(
                    "no simulated HTTP reply registered for {} {} (register one with Sim.httpReply!)",
                    key.0, key.1
                ),
            )
        })?;
        reply.secret_headers = secrets.iter().map(|header| header.name.clone()).collect();
        Ok(reply.response.clone())
    }
}

impl HttpClient for SimHttpClient {
    fn send(&self, request: &OutboundRequest) -> Result<OutboundResponse, HttpError> {
        self.reply(request, &[])
    }

    fn send_with_secrets<'a>(
        &self,
        request: &OutboundRequest,
        secrets: &[SecretHeader],
        setting: &dyn Fn(&str) -> Option<&'a str>,
    ) -> Result<OutboundResponse, HttpError> {
        if !secrets.is_empty() {
            if parse_url(&request.url)?.origin.scheme != Scheme::Https {
                return Err(HttpError::new(
                    "not_allowed",
                    "outbound secret headers require HTTPS",
                ));
            }
            validate_headers(&request.headers)?;
            let _ = resolve_secret_headers(&request.headers, secrets, setting)?;
        }
        self.reply(request, secrets)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn authorizes_settings_only_for_their_exact_https_destinations() {
        let default_port = parse_origin("https://api.example.com").unwrap();
        let other_port = parse_origin("https://api.example.com:8443").unwrap();
        let plain = parse_origin("http://api.example.com").unwrap();
        let allowed = [default_port.clone(), other_port.clone(), plain.clone()];
        let grants = SecretHeaderGrants::from_capabilities_json(
            r#"{"capabilities":{"http":{"secret_origins":{
                "API_KEY":["https://API.example.com:443"],
                "OTHER_KEY":["https://api.example.com:8443"]
            }}}}"#,
            &allowed,
        )
        .unwrap();
        assert!(grants.permits("API_KEY", &default_port));
        assert!(grants.permits("OTHER_KEY", &other_port));
        assert!(!grants.permits("API_KEY", &other_port));
        assert!(!grants.permits("API_KEY", &plain));
        assert!(!grants.permits("MISSING_KEY", &default_port));

        let no_grants = SecretHeaderGrants::from_capabilities_json("{}", &allowed).unwrap();
        assert!(!no_grants.permits("API_KEY", &default_port));
        for malformed in [
            r#"{"API_KEY":["http://api.example.com"]}"#,
            r#"{"API_KEY":["https://other.example.com"]}"#,
            r#"{"API_KEY":["https://api.example.com/"]}"#,
            r#"{"API_KEY":[false]}"#,
            r#"{"API_KEY":"https://api.example.com"}"#,
            r#"{"API_KEY":[],"API_KEY":["https://api.example.com"]}"#,
            "[]",
        ] {
            let json = format!(r#"{{"capabilities":{{"http":{{"secret_origins":{malformed}}}}}}}"#);
            assert!(SecretHeaderGrants::from_capabilities_json(&json, &allowed).is_err());
        }
    }

    #[test]
    fn validates_secret_header_prefix_and_duplicates_before_resolving_credentials() {
        let no_lookup = |_: &str| panic!("the credential must not be resolved");
        let header = SecretHeader {
            name: "Authorization".to_owned(),
            prefix: "Bearer ".to_owned(),
            setting: "API_KEY".to_owned(),
        };
        let duplicates = vec![("AUTHORIZATION".to_owned(), "public".to_owned())];
        let error = resolve_secret_headers(&duplicates, std::slice::from_ref(&header), &no_lookup)
            .err()
            .unwrap();
        assert_eq!(error.code, "invalid_request");

        let bad_prefix = SecretHeader {
            prefix: "Bearer \r\n".to_owned(),
            ..header
        };
        let error = resolve_secret_headers(&[], &[bad_prefix], &no_lookup)
            .err()
            .unwrap();
        assert_eq!(error.code, "invalid_request");
    }

    #[test]
    fn reports_missing_or_malformed_credentials_without_their_values() {
        let headers = [SecretHeader {
            name: "Authorization".to_owned(),
            prefix: "Bearer ".to_owned(),
            setting: "API_KEY".to_owned(),
        }];
        let missing = resolve_secret_headers(&[], &headers, &|_| None)
            .err()
            .unwrap();
        assert_eq!(missing.code, "not_allowed");
        let malformed = resolve_secret_headers(&[], &headers, &|_| Some("synthetic-value\0"))
            .err()
            .unwrap();
        assert_eq!(malformed.code, "invalid_request");
        assert!(!malformed.to_string().contains("synthetic-value"));

        let resolved = resolve_secret_headers(&[], &headers, &|_| Some("synthetic-value")).unwrap();
        assert_eq!(resolved[0].name, "Authorization");
        assert_eq!(resolved[0].prefix, "Bearer ");
        assert_eq!(resolved[0].value, "synthetic-value");
    }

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
    fn simulated_secret_headers_expose_only_their_names() {
        let url = "https://api.example.com";
        let client = SimHttpClient::new();
        client.set_reply(
            "GET",
            url,
            OutboundResponse {
                status: 201,
                headers: vec![],
                body: vec![],
            },
        );
        let request = OutboundRequest {
            method: "GET".into(),
            url: url.into(),
            headers: vec![("X-Plain".into(), "visible".into())],
            body: vec![],
        };
        let headers = [SecretHeader {
            name: "Authorization".into(),
            prefix: "Bearer ".into(),
            setting: "API_KEY".into(),
        }];
        assert!(!client.has_secret_header("GET", url, "Authorization"));
        client
            .send_with_secrets(&request, &headers, &|_| Some("synthetic-value"))
            .unwrap();
        assert!(client.has_secret_header("get", url, "AUTHORIZATION"));
        assert!(!client.has_secret_header("GET", url, "X-Plain"));
        assert!(!client.has_secret_header("GET", url, "API_KEY"));
        assert!(!client.has_secret_header("GET", url, "synthetic-value"));

        client.send(&request).unwrap();
        assert!(!client.has_secret_header("GET", url, "Authorization"));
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

    #[test]
    fn sim_http_client_remembers_what_was_sent() {
        let url = "https://api.example.com/mail";
        let client = SimHttpClient::new();
        let request = |url: &str, body: &str| OutboundRequest {
            method: "POST".into(),
            url: url.into(),
            headers: vec![("Content-Type".into(), "text/plain".into())],
            body: body.into(),
        };
        let secret = [SecretHeader {
            name: "Authorization".into(),
            prefix: "Bearer ".into(),
            setting: "API_KEY".into(),
        }];
        assert!(client.sent_to("POST", url).is_empty());

        // Without a reply, and with the client down.
        assert!(client.send(&request(url, "one")).is_err());
        client.set_down(true);
        assert!(client.send(&request(url, "two")).is_err());
        client.set_down(false);
        client.set_reply(
            "POST",
            url,
            OutboundResponse {
                status: 202,
                headers: vec![],
                body: vec![],
            },
        );
        client
            .send_with_secrets(&request(url, "three"), &secret, &|_| {
                Some("synthetic-value")
            })
            .unwrap();
        // Not to this URL, or refused before it could go out.
        let _ = client.send(&request("https://api.example.com/mail?x=1", "other"));
        assert!(client.send(&request("no url", "bad")).is_err());
        assert!(
            client
                .send_with_secrets(&request(url, "bad"), &secret, &|_| None)
                .is_err()
        );

        let sent = client.sent_to("post", url);
        let bodies: Vec<_> = sent.iter().map(|request| request.body.as_slice()).collect();
        assert_eq!(bodies, [b"one".as_slice(), b"two", b"three"]);
        assert_eq!(sent[0], request(url, "one"));
        assert_eq!(
            sent[2].headers,
            [
                ("Content-Type".into(), "text/plain".into()),
                ("Authorization".into(), String::new()),
            ]
        );
        assert!(!format!("{sent:?}").contains("synthetic-value"));
        assert!(client.sent_to("GET", url).is_empty());
        assert!(
            client
                .sent_to("POST", "https://api.example.com/MAIL")
                .is_empty()
        );
    }
}
