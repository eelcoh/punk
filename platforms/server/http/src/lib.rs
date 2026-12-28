//! Capability-gated outbound HTTP/HTTPS client for punk's server platform (ADR 0005, #104).
//!
//! Security properties enforced on every request:
//! - **Exact-origin allow-list**: only `(scheme, host, port)` origins listed in
//!   `capabilities.json` (`"capabilities"."http"."allow"`) are permitted.
//! - **SSRF & DNS-rebinding defense**: DNS is resolved once per request; if any resolved address
//!   is loopback, private (RFC 1918 / RFC 4193), link-local/metadata (`169.254.0.0/16`,
//!   `fe80::/10`), CGNAT (`100.64.0.0/10`), unspecified, multicast, or an IPv4-mapped/NAT64
//!   equivalent, the request is rejected (`code = "ssrf"`). Link-local/metadata addresses
//!   (`169.254.0.0/16`, `fe80::/10`, their IPv4-mapped/NAT64/embedded forms) and QEMU's
//!   secret-channel address (`10.0.2.100`, ADR 0026) remain unconditionally blocked even when
//!   `allow_private_ips(true)` is set. The TCP socket connects directly to the validated IP
//!   address, with TLS SNI and certificate verification pinned to the allowed hostname via `rustls`
//!   + `webpki-roots`.
//! - **No automatic redirects**: `3xx` responses are returned directly to the app so a remote
//!   server cannot redirect requests to disallowed hosts or internal IPs.
//! - **Strict bounds**: connect, write, and read timeouts plus hard header (64 KiB) and response
//!   body (default 1 MiB) size caps prevent slowloris and memory-exhaustion attacks.
//! - **Lockdown integration**: implements `ambit_lockdown::Grants` (`Grant::Connect(port)` for
//!   each allowed origin port, plus `Grant::Resolve` when any origin uses a hostname).

use std::io::{self, Read, Write};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, TcpStream, ToSocketAddrs};
use std::sync::{Arc, mpsc};
use std::time::{Duration, Instant};

#[cfg(not(target_os = "hermit"))]
use ambit_lockdown::{Grant, Grants};
use punk_server::http_client::{
    ResolvedSecretHeader, SecretHeader, SecretHeaderGrants, is_tchar, resolve_secret_headers,
    validate_headers,
};
use punk_server::{
    HttpClient, HttpError, Limits, Origin, OutboundRequest, OutboundResponse, Scheme, parse_origin,
    parse_url,
};
use rustls::pki_types::ServerName;
use rustls::{ClientConfig, ClientConnection, RootCertStore, StreamOwned};

#[cfg(any(test, feature = "otel"))]
pub mod telemetry;

#[cfg(any(test, target_os = "hermit"))]
mod hermit_deadline;

/// Default timeout for connect, write, and read operations.
pub const DEFAULT_TIMEOUT: Duration = Duration::from_secs(10);

/// Default maximum response body size (1 MiB).
pub const DEFAULT_MAX_RESPONSE_BYTES: usize = 1024 * 1024;

/// Maximum size of HTTP response status line + headers (64 KiB).
const MAX_HEADER_BYTES: usize = 64 * 1024;

/// Outbound HTTP/HTTPS client bound to an explicit origin allow-list.
#[derive(Clone)]
pub struct Client {
    allowed: Vec<Origin>,
    secret_origins: SecretHeaderGrants,
    tls: Arc<ClientConfig>,
    timeout: Duration,
    max_response_bytes: usize,
    allow_private_ips: bool,
    #[cfg(target_os = "hermit")]
    pending: Arc<std::sync::Mutex<hermit_deadline::Pending<OutboundResponse>>>,
}

impl Client {
    /// Builds a client from the app's `capabilities.json` (written by `punk check --schema`).
    ///
    /// Refuses an empty or hand-rolled JSON without a non-empty `"platform"` string (such as `{}`
    /// written by `build.rs` when `capabilities.json` is missing), parses
    /// `"capabilities"."http"."allow"`, and caps the outbound timeout at half of
    /// `"limits"."request-timeout"` (never raising it above [`DEFAULT_TIMEOUT`]) so a single
    /// outbound call cannot exhaust the inbound request budget.
    pub fn from_capabilities_json(capabilities_json: &str) -> Result<Self, HttpError> {
        let doc = punk_server::capabilities::Json::parse(capabilities_json)
            .map_err(|e| HttpError::new("invalid_request", e))?;
        match doc.get("platform") {
            Some(punk_server::capabilities::Json::String(p)) if !p.is_empty() => {}
            _ => {
                return Err(HttpError::new(
                    "invalid_request",
                    "capabilities.json is missing or empty (no \"platform\"): run `punk check --schema` before building the server",
                ));
            }
        }
        let raw_origins = punk_server::capabilities::http_allowed_origins(capabilities_json)
            .map_err(|e| HttpError::new("invalid_request", e))?;
        let origin_refs: Vec<&str> = raw_origins.iter().map(String::as_str).collect();
        let mut client = Self::new(&origin_refs)?;
        client.secret_origins =
            SecretHeaderGrants::from_capabilities_json(capabilities_json, &client.allowed)?;
        let limits = Limits::from_capabilities_json(capabilities_json)
            .map_err(|e| HttpError::new("invalid_request", e))?;
        if let Some(request_timeout) = limits.request_timeout {
            let half = (request_timeout / 2).max(Duration::from_millis(1));
            client.timeout = DEFAULT_TIMEOUT.min(half);
        }
        Ok(client)
    }

    /// Builds a client allowing only the exact origins in `allowed_origins`
    /// (e.g. `["https://api.example.com"]`).
    pub fn new(allowed_origins: &[&str]) -> Result<Self, HttpError> {
        let mut allowed = Vec::with_capacity(allowed_origins.len());
        for raw in allowed_origins {
            let origin = parse_origin(raw)?;
            if !allowed.contains(&origin) {
                allowed.push(origin);
            }
        }
        Ok(Self {
            allowed,
            secret_origins: SecretHeaderGrants::default(),
            tls: default_tls_config(),
            timeout: DEFAULT_TIMEOUT,
            max_response_bytes: DEFAULT_MAX_RESPONSE_BYTES,
            allow_private_ips: false,
            #[cfg(target_os = "hermit")]
            pending: Arc::new(std::sync::Mutex::new(hermit_deadline::Pending::default())),
        })
    }

    /// Sets the total per-request timeout (DNS + connect + write + read).
    pub fn with_timeout(mut self, timeout: Duration) -> Self {
        self.timeout = timeout;
        self
    }

    /// Sets the maximum response body size in bytes.
    pub fn with_max_response_bytes(mut self, max_bytes: usize) -> Self {
        self.max_response_bytes = max_bytes;
        self
    }

    /// Allows connections to private and loopback IP addresses.
    ///
    /// Disabled by default (`false`) to prevent SSRF; intended only for local development or
    /// localhost integration tests. Link-local/metadata ranges (`169.254.0.0/16`, `fe80::/10`,
    /// their IPv4-mapped/NAT64 forms) and QEMU's secret-channel address (`10.0.2.100`) remain
    /// unconditionally blocked even when `allow_private_ips(true)` is enabled.
    pub fn allow_private_ips(mut self, allow: bool) -> Self {
        self.allow_private_ips = allow;
        self
    }

    /// The canonical allowed origins configured on this client.
    pub fn allowed_origins(&self) -> &[Origin] {
        &self.allowed
    }

    fn resolve_and_validate(
        &self,
        origin: &Origin,
        deadline: Instant,
    ) -> Result<Vec<SocketAddr>, HttpError> {
        self.resolve_and_validate_limited(origin, deadline, usize::MAX)
    }

    fn resolve_and_validate_limited(
        &self,
        origin: &Origin,
        deadline: Instant,
        max_addrs: usize,
    ) -> Result<Vec<SocketAddr>, HttpError> {
        let addrs: Vec<SocketAddr> = if let Ok(ip) = origin.host.parse::<IpAddr>() {
            vec![SocketAddr::new(ip, origin.port)]
        } else {
            let rem = remaining_timeout(deadline)?;
            let host = origin.host.clone();
            let port = origin.port;
            let (tx, rx) = mpsc::channel();
            std::thread::Builder::new()
                .name("punk-http-dns".into())
                .spawn(move || {
                    let res = (host.as_str(), port)
                        .to_socket_addrs()
                        .map(|iter| iter.take(max_addrs.saturating_add(1)).collect::<Vec<_>>());
                    let _ = tx.send(res);
                })
                .map_err(|_| HttpError::new("network", "DNS lookup worker could not start"))?;
            match rx.recv_timeout(rem) {
                Ok(Ok(addrs)) => addrs,
                Ok(Err(e)) => {
                    return Err(HttpError::new("network", format!("DNS lookup failed: {e}")));
                }
                Err(mpsc::RecvTimeoutError::Timeout) => {
                    return Err(HttpError::new("timeout", "DNS lookup timed out"));
                }
                Err(mpsc::RecvTimeoutError::Disconnected) => {
                    return Err(HttpError::new("network", "DNS lookup thread terminated"));
                }
            }
        };
        if addrs.len() > max_addrs {
            return Err(HttpError::new("network", "too many resolved addresses"));
        }
        if addrs.is_empty() {
            return Err(HttpError::new(
                "network",
                format!("DNS lookup returned no addresses for {}", origin.host),
            ));
        }
        self.validate_addrs(origin, &addrs)?;
        Ok(addrs)
    }

    fn validate_addrs(&self, origin: &Origin, addrs: &[SocketAddr]) -> Result<(), HttpError> {
        for addr in addrs {
            if is_always_blocked_ip(addr.ip()) {
                return Err(HttpError::new(
                    "ssrf",
                    format!(
                        "refused connection to metadata/link-local address {} for {}",
                        addr.ip(),
                        origin.canonical()
                    ),
                ));
            }
            if !self.allow_private_ips && is_blocked_ip(addr.ip()) {
                return Err(HttpError::new(
                    "ssrf",
                    format!(
                        "refused connection to non-public address {} for {}",
                        addr.ip(),
                        origin.canonical()
                    ),
                ));
            }
        }
        Ok(())
    }
    fn exchange(
        &self,
        request: &OutboundRequest,
        origin: &Origin,
        target: &str,
        secret_headers: &[ResolvedSecretHeader<'_, '_>],
        addrs: &[SocketAddr],
        deadline: Instant,
    ) -> Result<OutboundResponse, HttpError> {
        let wire_req = build_http1_request(request, origin, target, secret_headers);
        let head_method = request.method.eq_ignore_ascii_case("HEAD");
        #[cfg(target_os = "hermit")]
        {
            // connect AND socket Drop can wait in the kernel. Keep both inside
            // one helper shared by clones, without borrowing caller data or
            // retaining a Client (and thus its own pending receiver).
            let mut pending = self.pending.try_lock().map_err(|_| {
                HttpError::new("timeout", "outbound HTTP exchange is already pending")
            })?;
            let addrs = addrs.to_vec();
            let origin = origin.clone();
            let tls = Arc::clone(&self.tls);
            let max_response_bytes = self.max_response_bytes;
            pending.run(deadline, move || {
                let stream = connect_addresses(&addrs, deadline)?;
                stream.set_nonblocking(true).map_err(|_| {
                    HttpError::new("network", "could not enable nonblocking HTTP I/O")
                })?;
                exchange_connected(
                    stream,
                    &origin,
                    &wire_req,
                    head_method,
                    &tls,
                    max_response_bytes,
                    deadline,
                )
            })
        }
        #[cfg(not(target_os = "hermit"))]
        exchange_connected(
            connect_addresses(addrs, deadline)?,
            origin,
            &wire_req,
            head_method,
            &self.tls,
            self.max_response_bytes,
            deadline,
        )
    }
}

/// The connected socket is dropped before this function returns. On Hermit
/// that cleanup must stay in the helper: the kernel awaits the peer's FIN even
/// when the socket has O_NONBLOCK set.
fn exchange_connected(
    stream: TcpStream,
    origin: &Origin,
    wire_req: &[u8],
    head_method: bool,
    tls: &Arc<ClientConfig>,
    max_response_bytes: usize,
    deadline: Instant,
) -> Result<OutboundResponse, HttpError> {
    let deadline_stream = DeadlineStream { stream, deadline };
    match origin.scheme {
        Scheme::Http => {
            let mut s = deadline_stream;
            send_and_read(&mut s, wire_req, head_method, deadline, max_response_bytes)
        }
        Scheme::Https => {
            let server_name = ServerName::try_from(origin.host.clone()).map_err(|e| {
                HttpError::new(
                    "invalid_request",
                    format!("invalid TLS server name {:?}: {e}", origin.host),
                )
            })?;
            let conn = ClientConnection::new(Arc::clone(tls), server_name)
                .map_err(|e| HttpError::new("network", format!("TLS setup failed: {e}")))?;
            let mut tls_stream = StreamOwned::new(conn, deadline_stream);
            send_and_read(
                &mut tls_stream,
                wire_req,
                head_method,
                deadline,
                max_response_bytes,
            )
        }
    }
}

fn connect_addresses(addrs: &[SocketAddr], deadline: Instant) -> Result<TcpStream, HttpError> {
    let mut last_err: Option<io::Error> = None;
    let mut connected: Option<TcpStream> = None;
    for addr in addrs {
        #[cfg(not(target_os = "hermit"))]
        let connection = TcpStream::connect_timeout(addr, remaining_timeout(deadline)?);
        #[cfg(target_os = "hermit")]
        let connection = {
            remaining_timeout(deadline)?;
            // The caller's one pending helper bounds this blocking kernel call.
            TcpStream::connect(addr)
        };
        match connection {
            Ok(stream) => {
                connected = Some(stream);
                break;
            }
            Err(e) => last_err = Some(e),
        }
    }
    let stream = connected.ok_or_else(|| match last_err {
        Some(e) if is_timeout(&e) => HttpError::new("timeout", format!("connect timed out: {e}")),
        Some(e) => HttpError::new("network", format!("connect failed: {e}")),
        None => HttpError::new("network", "no address could be connected"),
    })?;

    Ok(stream)
}

/// One absolute I/O deadline. Native sockets reset SO_RCVTIMEO/SO_SNDTIMEO
/// before each operation; Hermit uses bounded nonblocking polling because its
/// kernel does not implement those socket options.
struct DeadlineStream {
    stream: TcpStream,
    deadline: Instant,
}

#[cfg(not(target_os = "hermit"))]
impl DeadlineStream {
    fn remaining_io(&self) -> io::Result<Duration> {
        self.deadline
            .checked_duration_since(Instant::now())
            .filter(|d| !d.is_zero())
            .ok_or_else(|| {
                io::Error::new(io::ErrorKind::TimedOut, "outbound HTTP request timed out")
            })
    }
}

impl Read for DeadlineStream {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        #[cfg(target_os = "hermit")]
        return hermit_deadline::poll_io(self.deadline, || self.stream.read(buf));
        #[cfg(not(target_os = "hermit"))]
        loop {
            let rem = self.remaining_io()?;
            self.stream.set_read_timeout(Some(rem))?;
            match self.stream.read(buf) {
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                other => return other,
            }
        }
    }
}

impl Write for DeadlineStream {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        #[cfg(target_os = "hermit")]
        return hermit_deadline::poll_io(self.deadline, || self.stream.write(buf));
        #[cfg(not(target_os = "hermit"))]
        loop {
            let rem = self.remaining_io()?;
            self.stream.set_write_timeout(Some(rem))?;
            match self.stream.write(buf) {
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                other => return other,
            }
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        #[cfg(target_os = "hermit")]
        return hermit_deadline::poll_io(self.deadline, || self.stream.flush());
        #[cfg(not(target_os = "hermit"))]
        {
            let rem = self.remaining_io()?;
            self.stream.set_write_timeout(Some(rem))?;
            self.stream.flush()
        }
    }
}

impl HttpClient for Client {
    fn send(&self, request: &OutboundRequest) -> Result<OutboundResponse, HttpError> {
        self.send_with_secrets(request, &[], &|_| None)
    }

    fn send_with_secrets<'a>(
        &self,
        request: &OutboundRequest,
        secrets: &[SecretHeader],
        setting: &dyn Fn(&str) -> Option<&'a str>,
    ) -> Result<OutboundResponse, HttpError> {
        validate_method(&request.method)?;
        validate_headers(&request.headers)?;
        let parsed = parse_url(&request.url)?;
        if !self.allowed.contains(&parsed.origin) {
            return Err(HttpError::new(
                "not_allowed",
                format!(
                    "outbound HTTP origin {} is not in [capabilities.http].allow",
                    parsed.origin.canonical()
                ),
            ));
        }

        if secrets
            .iter()
            .any(|header| !self.secret_origins.permits(&header.setting, &parsed.origin))
        {
            return Err(HttpError::new(
                "not_allowed",
                "the request origin is not approved for an outbound secret header",
            ));
        }
        let secret_headers = resolve_secret_headers(&request.headers, secrets, setting)?;

        let now = Instant::now();
        let mut deadline = now + self.timeout;
        let mut capped_by_request = false;
        if let Some(req_deadline) = punk_server::request_deadline() {
            if req_deadline <= now {
                punk_server::mark_request_timeout();
                return Err(HttpError::new("timeout", "request timed out"));
            }
            if req_deadline < deadline {
                deadline = req_deadline;
                capped_by_request = true;
            }
        }
        let result = (|| {
            let addrs = self.resolve_and_validate(&parsed.origin, deadline)?;

            self.exchange(
                request,
                &parsed.origin,
                &parsed.target,
                &secret_headers,
                &addrs,
                deadline,
            )
        })();
        if let Err(ref err) = result
            && err.code == "timeout"
            && (capped_by_request || punk_server::remaining_timeout() == Some(Duration::ZERO))
        {
            punk_server::mark_request_timeout();
        }
        result.map_err(|error| {
            if secret_headers.is_empty() {
                error
            } else {
                // A server can echo a received field in a malformed response. Keep its
                // raw HTTP bytes out of diagnostics for requests that carried credentials.
                HttpError::new(
                    error.code,
                    "outbound HTTP request with secret headers failed",
                )
            }
        })
    }
}

#[cfg(not(target_os = "hermit"))]
impl Grants for Client {
    fn grants(&self) -> Vec<Grant> {
        let mut grants = Vec::new();
        for origin in &self.allowed {
            let connect = Grant::Connect(origin.port);
            if !grants.contains(&connect) {
                grants.push(connect);
            }
            if origin.host.parse::<IpAddr>().is_err() && !grants.contains(&Grant::Resolve) {
                grants.push(Grant::Resolve);
            }
        }
        grants
    }
}

fn default_tls_config() -> Arc<ClientConfig> {
    let roots = RootCertStore {
        roots: webpki_roots::TLS_SERVER_ROOTS.to_vec(),
    };
    let config =
        ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions()
            .expect("default rustls protocol versions are valid")
            .with_root_certificates(roots)
            .with_no_client_auth();
    Arc::new(config)
}

const QEMU_SECRET_CHANNEL_V4: Ipv4Addr = Ipv4Addr::new(10, 0, 2, 100);

/// True when `ip` is a link-local/metadata address (`169.254.0.0/16`, `fe80::/10`), any of
/// their IPv4-mapped/NAT64/embedded IPv6 forms, or QEMU's secret-channel endpoint (`10.0.2.100`).
///
/// These addresses are blocked unconditionally even when [`Client::allow_private_ips`] is enabled.
pub fn is_always_blocked_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => is_always_blocked_v4(v4),
        IpAddr::V6(v6) => is_always_blocked_v6(v6),
    }
}

fn is_always_blocked_v4(ip: Ipv4Addr) -> bool {
    ip.is_link_local() || ip == QEMU_SECRET_CHANNEL_V4
}

fn v4_from_u16s(hi: u16, lo: u16) -> Ipv4Addr {
    Ipv4Addr::new(
        (hi >> 8) as u8,
        (hi & 0xff) as u8,
        (lo >> 8) as u8,
        (lo & 0xff) as u8,
    )
}

fn nat64_well_known_v4(ip: Ipv6Addr) -> Option<Ipv4Addr> {
    let segs = ip.segments();
    if segs[..6] == [0x0064, 0xff9b, 0, 0, 0, 0] {
        Some(v4_from_u16s(segs[6], segs[7]))
    } else {
        None
    }
}

fn is_always_blocked_v6(ip: Ipv6Addr) -> bool {
    // IPv4-mapped addresses (::ffff:0:0/96): cover ::ffff:169.254.0.0/112 and ::ffff:10.0.2.100.
    if let Some(v4) = ip.to_ipv4_mapped() {
        return is_always_blocked_v4(v4);
    }
    // Well-known NAT64 prefix (64:ff9b::/96): cover 64:ff9b::169.254.0.0/112 and 64:ff9b::10.0.2.100.
    if let Some(v4) = nat64_well_known_v4(ip) {
        return is_always_blocked_v4(v4);
    }
    let segs = ip.segments();
    // IPv6 link-local (fe80::/10)
    (segs[0] & 0xffc0) == 0xfe80
        // Local-use NAT64 /96 (64:ff9b:1::/96)
        || (segs[..6] == [0x0064, 0xff9b, 0x0001, 0, 0, 0]
            && is_always_blocked_v4(v4_from_u16s(segs[6], segs[7])))
        // IPv4-translated (::ffff:0:0:0/96) and IPv4-compatible (::/96)
        || ((segs[..6] == [0, 0, 0, 0, 0xffff, 0] || segs[..6] == [0, 0, 0, 0, 0, 0])
            && is_always_blocked_v4(v4_from_u16s(segs[6], segs[7])))
        // Deprecated 6to4 (2002::/16) carrying embedded IPv4
        || (segs[0] == 0x2002 && is_always_blocked_v4(v4_from_u16s(segs[1], segs[2])))
}

/// True when `ip` is a loopback, private, link-local (including cloud metadata `169.254.169.254`),
/// CGNAT (`100.64.0.0/10`), unspecified, broadcast, multicast, reserved, or IPv4-mapped IPv6
/// equivalent address.
pub fn is_blocked_ip(ip: IpAddr) -> bool {
    is_always_blocked_ip(ip)
        || match ip {
            IpAddr::V4(v4) => is_private_or_special_v4(v4),
            IpAddr::V6(v6) => is_private_or_special_v6(v6),
        }
}

fn is_private_or_special_v4(ip: Ipv4Addr) -> bool {
    let [a, b, c, _] = ip.octets();
    ip.is_private()
        || ip.is_loopback()
        || ip.is_link_local()
        || ip.is_broadcast()
        || ip.is_documentation()
        || ip.is_multicast()
        || ip.is_unspecified()
        || a == 0 // 0.0.0.0/8 "this network"
        || (a == 100 && (64..=127).contains(&b)) // 100.64.0.0/10 CGNAT (RFC 6598)
        || (a == 192 && b == 0 && c == 0) // 192.0.0.0/24 IETF protocol assignments
        || (a == 192 && b == 88 && c == 99) // 192.88.99.0/24 deprecated 6to4 relay anycast
        || (a == 198 && (b == 18 || b == 19)) // 198.18.0.0/15 benchmarking
        || a >= 240 // 240.0.0.0/4 reserved
}

fn is_private_or_special_v6(ip: Ipv6Addr) -> bool {
    // IPv4-mapped addresses (::ffff:0:0/96): validate the embedded IPv4 address.
    if let Some(v4) = ip.to_ipv4_mapped() {
        return is_private_or_special_v4(v4);
    }
    // Well-known NAT64 / DNS64 prefix (64:ff9b::/96, RFC 6052): validate the embedded IPv4
    // address so public APIs remain reachable on IPv6-only networks while internal IPv4
    // destinations stay blocked. Local-use NAT64 (64:ff9b:1::/48) falls outside 2000::/3 and
    // stays blocked below.
    if let Some(v4) = nat64_well_known_v4(ip) {
        return is_private_or_special_v4(v4);
    }
    let segs = ip.segments();
    // Fail-closed allow-list: only Global Unicast (2000::/3) is permitted. This automatically
    // blocks unspecified (::), loopback (::1), IPv4-compatible (::/96), IPv4-translated
    // (::ffff:0:0:0/96), discard-only (100::/64), local-use NAT64 (64:ff9b:1::/48), unique-local
    // (fc00::/7), link-local (fe80::/10), deprecated site-local (fec0::/10), multicast
    // (ff00::/8), and all reserved/unallocated prefixes.
    if (segs[0] & 0xe000) != 0x2000 {
        return true;
    }
    // Special-purpose ranges inside 2000::/3:
    // - 2001::/23: IETF protocol assignments (includes Teredo 2001::/32, Benchmarking
    //   2001:2::/48, ORCHID 2001:10::/28 and ORCHIDv2 2001:20::/28)
    // - 2001:db8::/32: documentation (RFC 3849)
    // - 2002::/16: deprecated 6to4 (RFC 3056 / RFC 7526), which embeds IPv4 addresses
    // - 3fff::/20: documentation (RFC 9637)
    (segs[0] == 0x2001 && (segs[1] & 0xfe00) == 0x0000)
        || (segs[0] == 0x2001 && segs[1] == 0x0db8)
        || segs[0] == 0x2002
        || (segs[0] == 0x3fff && (segs[1] & 0xf000) == 0x0000)
}

fn validate_method(method: &str) -> Result<(), HttpError> {
    if method.is_empty() || !method.bytes().all(is_tchar) {
        return Err(HttpError::new(
            "invalid_request",
            format!("invalid HTTP method: {method:?}"),
        ));
    }
    Ok(())
}

fn build_http1_request(
    req: &OutboundRequest,
    origin: &Origin,
    target: &str,
    secret_headers: &[ResolvedSecretHeader<'_, '_>],
) -> Vec<u8> {
    let mut buf = Vec::with_capacity(256 + req.body.len());
    let _ = write!(
        buf,
        "{} {} HTTP/1.1\r\nHost: {}\r\nConnection: close\r\n",
        req.method,
        target,
        origin.host_header()
    );
    if !req.body.is_empty()
        || req.method.eq_ignore_ascii_case("POST")
        || req.method.eq_ignore_ascii_case("PUT")
        || req.method.eq_ignore_ascii_case("PATCH")
    {
        let _ = write!(buf, "Content-Length: {}\r\n", req.body.len());
    }
    for (name, value) in &req.headers {
        let _ = write!(buf, "{name}: {value}\r\n");
    }
    for header in secret_headers {
        let _ = write!(
            buf,
            "{}: {}{}\r\n",
            header.name, header.prefix, header.value
        );
    }
    buf.extend_from_slice(b"\r\n");
    buf.extend_from_slice(&req.body);
    buf
}

fn remaining_timeout(deadline: Instant) -> Result<Duration, HttpError> {
    deadline
        .checked_duration_since(Instant::now())
        .filter(|d| !d.is_zero())
        .ok_or_else(|| HttpError::new("timeout", "outbound HTTP request timed out"))
}

fn is_timeout(err: &io::Error) -> bool {
    matches!(
        err.kind(),
        io::ErrorKind::TimedOut | io::ErrorKind::WouldBlock
    )
}

fn map_io_err(context: &str, err: io::Error) -> HttpError {
    if is_timeout(&err) {
        HttpError::new("timeout", format!("{context}: {err}"))
    } else {
        HttpError::new("network", format!("{context}: {err}"))
    }
}

fn send_and_read<S: Read + Write>(
    stream: &mut S,
    wire_req: &[u8],
    head_method: bool,
    deadline: Instant,
    max_response_bytes: usize,
) -> Result<OutboundResponse, HttpError> {
    stream
        .write_all(wire_req)
        .map_err(|e| map_io_err("write failed", e))?;
    stream.flush().map_err(|e| map_io_err("flush failed", e))?;

    // Read until end of header block (`\r\n\r\n`), capped at MAX_HEADER_BYTES.
    let mut raw = Vec::with_capacity(4096);
    let mut chunk = [0u8; 4096];
    let header_end = loop {
        remaining_timeout(deadline)?;
        if let Some(pos) = find_header_end(&raw) {
            break pos;
        }
        if raw.len() >= MAX_HEADER_BYTES {
            return Err(HttpError::new(
                "too_large",
                "response headers exceeded 64 KiB limit",
            ));
        }
        let n = stream
            .read(&mut chunk)
            .map_err(|e| map_io_err("read headers failed", e))?;
        if n == 0 {
            return Err(HttpError::new(
                "network",
                "connection closed before HTTP response headers completed",
            ));
        }
        raw.extend_from_slice(&chunk[..n]);
    };

    let header_bytes = &raw[..header_end];
    let leftover = &raw[header_end + 4..];

    let header_text = std::str::from_utf8(header_bytes)
        .map_err(|_| HttpError::new("network", "response headers are not valid UTF-8"))?;
    let mut lines = header_text.split("\r\n");
    let status_line = lines
        .next()
        .ok_or_else(|| HttpError::new("network", "empty HTTP response"))?;
    let status = parse_status_line(status_line)?;

    let mut headers = Vec::new();
    let mut content_length: Option<usize> = None;
    let mut chunked = false;

    for line in lines {
        if line.is_empty() {
            continue;
        }
        let Some((name, value)) = line.split_once(':') else {
            return Err(HttpError::new("network", "malformed HTTP response header"));
        };
        let lower_name = name.trim().to_ascii_lowercase();
        let trimmed_val = value.trim().to_owned();
        if lower_name == "content-length" {
            let parsed_len: usize = trimmed_val.parse().map_err(|_| {
                HttpError::new(
                    "network",
                    format!("invalid Content-Length: {trimmed_val:?}"),
                )
            })?;
            if let Some(prev) = content_length
                && prev != parsed_len
            {
                return Err(HttpError::new(
                    "network",
                    "conflicting Content-Length headers",
                ));
            }
            content_length = Some(parsed_len);
        } else if lower_name == "transfer-encoding"
            && trimmed_val
                .split(',')
                .any(|part| part.trim().eq_ignore_ascii_case("chunked"))
        {
            chunked = true;
        }
        headers.push((lower_name, trimmed_val));
    }

    let body = if head_method || status == 204 || status == 304 || (100..200).contains(&status) {
        Vec::new()
    } else if chunked {
        read_chunked_body(stream, leftover, deadline, max_response_bytes)?
    } else if let Some(len) = content_length {
        if len > max_response_bytes {
            return Err(HttpError::new(
                "too_large",
                format!("response body ({len} bytes) exceeds limit of {max_response_bytes} bytes"),
            ));
        }
        read_exact_body(stream, leftover, len, deadline)?
    } else {
        read_eof_body(stream, leftover, deadline, max_response_bytes)?
    };

    Ok(OutboundResponse {
        status,
        headers,
        body,
    })
}

fn find_header_end(buf: &[u8]) -> Option<usize> {
    buf.windows(4).position(|w| w == b"\r\n\r\n")
}

fn parse_status_line(line: &str) -> Result<u16, HttpError> {
    let mut parts = line.splitn(3, ' ');
    let version = parts
        .next()
        .ok_or_else(|| HttpError::new("network", "missing HTTP version"))?;
    if !version.starts_with("HTTP/1.") {
        return Err(HttpError::new(
            "network",
            format!("unexpected HTTP version {version:?}"),
        ));
    }
    let code_str = parts
        .next()
        .ok_or_else(|| HttpError::new("network", "missing HTTP status code"))?;
    let status: u16 = code_str
        .parse()
        .map_err(|_| HttpError::new("network", format!("invalid HTTP status {code_str:?}")))?;
    if !(100..=999).contains(&status) {
        return Err(HttpError::new(
            "network",
            format!("HTTP status {status} out of range"),
        ));
    }
    Ok(status)
}

fn read_exact_body<S: Read>(
    stream: &mut S,
    leftover: &[u8],
    len: usize,
    deadline: Instant,
) -> Result<Vec<u8>, HttpError> {
    let mut body = Vec::with_capacity(len);
    let take = leftover.len().min(len);
    body.extend_from_slice(&leftover[..take]);
    let mut buf = [0u8; 8192];
    while body.len() < len {
        remaining_timeout(deadline)?;
        let want = (len - body.len()).min(buf.len());
        let n = stream
            .read(&mut buf[..want])
            .map_err(|e| map_io_err("read body failed", e))?;
        if n == 0 {
            return Err(HttpError::new(
                "network",
                "connection closed before Content-Length bytes were received",
            ));
        }
        body.extend_from_slice(&buf[..n]);
    }
    Ok(body)
}

fn read_eof_body<S: Read>(
    stream: &mut S,
    leftover: &[u8],
    deadline: Instant,
    max_bytes: usize,
) -> Result<Vec<u8>, HttpError> {
    if leftover.len() > max_bytes {
        return Err(HttpError::new(
            "too_large",
            format!("response body exceeds limit of {max_bytes} bytes"),
        ));
    }
    let mut body = leftover.to_vec();
    let mut buf = [0u8; 8192];
    loop {
        remaining_timeout(deadline)?;
        let n = match stream.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => n,
            // Do not swallow UnexpectedEof: over TLS, rustls returns UnexpectedEof when the peer
            // closes TCP without a TLS close_notify (possible truncation), whereas a clean EOF
            // (plain TCP FIN or verified TLS close_notify) returns Ok(0).
            Err(e) => return Err(map_io_err("read body failed", e)),
        };
        if body.len().saturating_add(n) > max_bytes {
            return Err(HttpError::new(
                "too_large",
                format!("response body exceeds limit of {max_bytes} bytes"),
            ));
        }
        body.extend_from_slice(&buf[..n]);
    }
    Ok(body)
}

fn read_chunked_body<S: Read>(
    stream: &mut S,
    leftover: &[u8],
    deadline: Instant,
    max_bytes: usize,
) -> Result<Vec<u8>, HttpError> {
    let mut raw = leftover.to_vec();
    let mut pos = 0usize;
    let mut out = Vec::new();
    let mut tmp = [0u8; 4096];

    loop {
        // Ensure we have the chunk-size line ending with `\r\n`.
        let crlf = loop {
            if let Some(rel) = raw[pos..].windows(2).position(|w| w == b"\r\n") {
                break pos + rel;
            }
            if raw.len() - pos > 1024 {
                return Err(HttpError::new("network", "chunk size line too long"));
            }
            remaining_timeout(deadline)?;
            let n = stream
                .read(&mut tmp)
                .map_err(|e| map_io_err("read chunk header failed", e))?;
            if n == 0 {
                return Err(HttpError::new(
                    "network",
                    "unexpected EOF while reading chunked response",
                ));
            }
            raw.extend_from_slice(&tmp[..n]);
        };

        let size_line = std::str::from_utf8(&raw[pos..crlf])
            .map_err(|_| HttpError::new("network", "chunk size is not UTF-8"))?;
        let size_hex = size_line.split(';').next().unwrap_or("").trim();
        let chunk_len = usize::from_str_radix(size_hex, 16)
            .map_err(|_| HttpError::new("network", format!("invalid chunk size {size_hex:?}")))?;
        pos = crlf + 2;

        if chunk_len == 0 {
            break;
        }
        if out.len().saturating_add(chunk_len) > max_bytes {
            return Err(HttpError::new(
                "too_large",
                format!("chunked response body exceeds limit of {max_bytes} bytes"),
            ));
        }

        // Ensure we have `chunk_len` bytes + trailing `\r\n`.
        let need = chunk_len + 2;
        while raw.len() - pos < need {
            remaining_timeout(deadline)?;
            let n = stream
                .read(&mut tmp)
                .map_err(|e| map_io_err("read chunk body failed", e))?;
            if n == 0 {
                return Err(HttpError::new(
                    "network",
                    "unexpected EOF inside chunked response body",
                ));
            }
            raw.extend_from_slice(&tmp[..n]);
        }
        out.extend_from_slice(&raw[pos..pos + chunk_len]);
        if &raw[pos + chunk_len..pos + chunk_len + 2] != b"\r\n" {
            return Err(HttpError::new("network", "missing CRLF after chunk body"));
        }
        pos += need;
        if pos > 8192 {
            raw.drain(..pos);
            pos = 0;
        }
    }

    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;
    use std::thread;

    fn spawn_once(reply: &'static [u8], delay: Option<Duration>) -> u16 {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        thread::spawn(move || {
            if let Ok((mut stream, _)) = listener.accept() {
                let mut req_buf = [0u8; 4096];
                let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
                let _ = stream.read(&mut req_buf);
                if let Some(d) = delay {
                    thread::sleep(d);
                }
                let _ = stream.write_all(reply);
                let _ = stream.flush();
            }
        });
        port
    }

    #[test]
    fn ssrf_ip_filter_blocks_private_loopback_metadata_and_special_v6() {
        for blocked in [
            "127.0.0.1",
            "127.255.255.254",
            "10.0.0.1",
            "172.16.0.1",
            "192.168.1.1",
            "169.254.169.254",
            "100.64.0.1",
            "0.0.0.0",
            "192.88.99.1",
            "224.0.0.1",
            "::1",
            "::",
            "::7f00:1",
            "::a00:1",
            "::ffff:0:7f00:1",
            "100::1",
            "2001::1",
            "2001:db8::1",
            "2002:7f00:1::",
            "2002:a9fe:a9fe::",
            "3fff::1",
            "64:ff9b::127.0.0.1",
            "64:ff9b::169.254.169.254",
            "64:ff9b:1::93.184.216.34",
            "fc00::1",
            "fd12:3456::1",
            "fe80::1",
            "::ffff:127.0.0.1",
            "::ffff:169.254.169.254",
            "::ffff:10.0.0.1",
        ] {
            let ip: IpAddr = blocked.parse().unwrap();
            assert!(is_blocked_ip(ip), "expected {blocked} to be blocked");
        }
        for public in [
            "93.184.216.34",
            "1.1.1.1",
            "2606:2800:220:1:248:1893:25c8:1946",
            "2001:4860:4860::8888",
            "::ffff:93.184.216.34",
            "64:ff9b::93.184.216.34",
        ] {
            let ip: IpAddr = public.parse().unwrap();
            assert!(!is_blocked_ip(ip), "expected {public} to be allowed");
        }
    }

    #[test]
    fn capabilities_json_and_lockdown_grants_match_allowed_origins() {
        let json = r#"{
          "platform": "server",
          "capabilities": {
            "http": {
              "allow": [
                "https://api.example.com",
                "https://hooks.example.com:8443",
                "https://1.1.1.1"
              ]
            }
          },
          "limits": { "request-timeout": "3s" },
          "uses": {}
        }"#;
        let client = Client::from_capabilities_json(json).unwrap();
        assert_eq!(client.allowed_origins().len(), 3);
        assert_eq!(client.timeout, Duration::from_millis(1500));

        // Large inbound request-timeout never raises outbound timeout above DEFAULT_TIMEOUT.
        let large_json = r#"{
          "platform": "server",
          "capabilities": { "http": { "allow": ["https://api.example.com"] } },
          "limits": { "request-timeout": "60s" },
          "uses": {}
        }"#;
        let large = Client::from_capabilities_json(large_json).unwrap();
        assert_eq!(large.timeout, DEFAULT_TIMEOUT);

        #[cfg(not(target_os = "hermit"))]
        {
            let grants = client.grants();
            assert_eq!(
                grants,
                vec![Grant::Connect(443), Grant::Resolve, Grant::Connect(8443)]
            );
        }

        // Empty `{}` without `"platform"` is refused.
        assert!(Client::from_capabilities_json("{}").is_err());
    }

    #[test]
    fn refuses_secret_headers_before_dns_or_setting_lookup_when_origin_is_unbound() {
        let json = r#"{
            "platform":"server",
            "capabilities":{"http":{
                "allow":["https://api.example.com","https://other.example.com","http://api.example.com"],
                "secret_origins":{"API_KEY":["https://api.example.com"]}
            }}
        }"#;
        let client = Client::from_capabilities_json(json).unwrap();
        let secret = SecretHeader {
            name: "Authorization".into(),
            prefix: "Bearer ".into(),
            setting: "API_KEY".into(),
        };
        let request = |url: &str| OutboundRequest {
            method: "GET".into(),
            url: url.into(),
            headers: vec![],
            body: vec![],
        };
        for origin in ["https://other.example.com", "http://api.example.com"] {
            let error = client
                .send_with_secrets(&request(origin), std::slice::from_ref(&secret), &|_| {
                    panic!("an unapproved origin cannot resolve a setting")
                })
                .unwrap_err();
            assert_eq!(error.code, "not_allowed");
        }
        let error = client
            .send_with_secrets(&request("https://api.example.com"), &[secret], &|_| None)
            .unwrap_err();
        assert_eq!(error.code, "not_allowed");
    }

    #[test]
    #[ignore = "test/ci.sh generates a fresh loopback TLS certificate and test key"]
    fn sends_the_credential_to_the_authorized_https_receiver_and_redacts_errors() {
        use rustls::pki_types::pem::PemObject;
        use rustls::pki_types::{CertificateDer, PrivateKeyDer};
        use rustls::{ServerConfig, ServerConnection};
        use std::io::{BufRead, BufReader};

        let mut pem = Vec::new();
        std::io::stdin().read_to_end(&mut pem).unwrap();
        let mut certificates = CertificateDer::pem_slice_iter(&pem);
        let ca = certificates.next().unwrap().unwrap();
        let certificate = certificates.next().unwrap().unwrap();
        let key = PrivateKeyDer::from_pem_slice(&pem).unwrap();
        let mut trust = RootCertStore::empty();
        trust.add(ca).unwrap();
        let server_config = Arc::new(
            ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
                .with_safe_default_protocol_versions()
                .unwrap()
                .with_no_client_auth()
                .with_single_cert(vec![certificate], key)
                .unwrap(),
        );
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let origin = format!("https://{}", listener.local_addr().unwrap());
        let json = format!(
            r#"{{"platform":"server","capabilities":{{"http":{{"allow":["{origin}"],"secret_origins":{{"API_KEY":["{origin}"]}}}}}}}}"#,
        );
        let mut client = Client::from_capabilities_json(&json)
            .unwrap()
            .allow_private_ips(true);
        client.tls = Arc::new(
            ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
                .with_safe_default_protocol_versions()
                .unwrap()
                .with_root_certificates(trust)
                .with_no_client_auth(),
        );

        let credential = "synthetic-loopback-credential";
        let receiver = thread::spawn(move || {
            for response in [
                "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok".to_owned(),
                format!("HTTP/1.1 200 OK\r\nContent-Length: {credential}\r\n\r\n"),
            ] {
                let (stream, _) = listener.accept().unwrap();
                stream
                    .set_read_timeout(Some(Duration::from_secs(3)))
                    .unwrap();
                let tls = StreamOwned::new(
                    ServerConnection::new(Arc::clone(&server_config)).unwrap(),
                    stream,
                );
                let mut reader = BufReader::new(tls);
                let mut authorization = String::new();
                loop {
                    let mut line = String::new();
                    if reader.read_line(&mut line).unwrap() == 0 || line == "\r\n" {
                        break;
                    }
                    if line.starts_with("Authorization:") {
                        authorization = line;
                    }
                }
                assert_eq!(
                    authorization,
                    format!("Authorization: Bearer {credential}\r\n")
                );
                let mut tls = reader.into_inner();
                tls.write_all(response.as_bytes()).unwrap();
                tls.flush().unwrap();
            }
        });

        let request = OutboundRequest {
            method: "GET".into(),
            url: format!("{origin}/receive"),
            headers: vec![],
            body: vec![],
        };
        let fields = [SecretHeader {
            name: "Authorization".into(),
            prefix: "Bearer ".into(),
            setting: "API_KEY".into(),
        }];
        let resolve = |_: &str| Some(credential);
        let response = client
            .send_with_secrets(&request, &fields, &resolve)
            .unwrap();
        assert_eq!(response.body, b"ok");
        let error = client
            .send_with_secrets(&request, &fields, &resolve)
            .unwrap_err();
        assert_eq!(error.code, "network");
        assert!(!error.to_string().contains(credential));
        receiver.join().unwrap();
    }

    #[test]
    fn writes_secret_fields_to_the_wire_without_changing_request_metadata() {
        let origin = parse_origin("https://api.example.com").unwrap();
        let request = OutboundRequest {
            method: "POST".into(),
            url: "https://api.example.com/submit".into(),
            headers: vec![("X-Source".into(), "test".into())],
            body: b"body".to_vec(),
        };
        let secret_headers = [SecretHeader {
            name: "Authorization".into(),
            prefix: "Bearer ".into(),
            setting: "API_KEY".into(),
        }];
        let resolved = resolve_secret_headers(&request.headers, &secret_headers, &|_| {
            Some("synthetic-value")
        })
        .unwrap();
        let wire = build_http1_request(&request, &origin, "/submit", &resolved);
        let wire = std::str::from_utf8(&wire).unwrap();
        assert!(wire.contains("X-Source: test\r\nAuthorization: Bearer synthetic-value\r\n"));
        assert!(!format!("{request:?}").contains("synthetic-value"));
        assert!(wire.ends_with("\r\n\r\nbody"));
    }

    #[test]
    fn allow_list_ssrf_redirects_chunked_size_cap_and_timeout() {
        // 1. Default client blocks loopback with `ssrf` even when 127.0.0.1 is in allow-list.
        let port = spawn_once(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok", None);
        let origin = format!("http://127.0.0.1:{port}");
        let strict = Client::new(&[&origin]).unwrap();
        let err = strict
            .send(&OutboundRequest {
                method: "GET".into(),
                url: format!("{origin}/test"),
                headers: vec![],
                body: vec![],
            })
            .unwrap_err();
        assert_eq!(err.code, "ssrf");

        // Disallowed origin fails with `not_allowed` before touching DNS/network.
        let err = strict
            .send(&OutboundRequest {
                method: "GET".into(),
                url: "https://evil.example.com/steal".into(),
                headers: vec![],
                body: vec![],
            })
            .unwrap_err();
        assert_eq!(err.code, "not_allowed");

        // Header injection / Host override is refused with `invalid_request`.
        let err = strict
            .send(&OutboundRequest {
                method: "GET".into(),
                url: format!("{origin}/test"),
                headers: vec![("Host".into(), "evil.example.com".into())],
                body: vec![],
            })
            .unwrap_err();
        assert_eq!(err.code, "invalid_request");

        // 2. Roundtrip with allow_private_ips(true) succeeds.
        let local = Client::new(&[&origin]).unwrap().allow_private_ips(true);
        let resp = local
            .send(&OutboundRequest {
                method: "GET".into(),
                url: format!("{origin}/test"),
                headers: vec![("x-test".into(), "1".into())],
                body: vec![],
            })
            .unwrap();
        assert_eq!(resp.status, 200);
        assert_eq!(resp.body, b"ok");

        // 3. 302 redirect is returned verbatim (NOT followed to disallowed target).
        let rport = spawn_once(
            b"HTTP/1.1 302 Found\r\nLocation: http://169.254.169.254/latest/meta-data/\r\nContent-Length: 0\r\n\r\n",
            None,
        );
        let rorigin = format!("http://127.0.0.1:{rport}");
        let rclient = Client::new(&[&rorigin]).unwrap().allow_private_ips(true);
        let rresp = rclient
            .send(&OutboundRequest {
                method: "GET".into(),
                url: format!("{rorigin}/redir"),
                headers: vec![],
                body: vec![],
            })
            .unwrap();
        assert_eq!(rresp.status, 302);
        assert!(
            rresp
                .headers
                .iter()
                .any(|(k, v)| k == "location" && v.contains("169.254.169.254"))
        );

        // 4. Chunked transfer encoding decodes cleanly and enforces max_response_bytes.
        let cport = spawn_once(
            b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n",
            None,
        );
        let corigin = format!("http://127.0.0.1:{cport}");
        let cclient = Client::new(&[&corigin]).unwrap().allow_private_ips(true);
        let cresp = cclient
            .send(&OutboundRequest {
                method: "GET".into(),
                url: format!("{corigin}/chunked"),
                headers: vec![],
                body: vec![],
            })
            .unwrap();
        assert_eq!(cresp.body, b"hello world");

        // Oversized response is rejected with `too_large`.
        let bport = spawn_once(
            b"HTTP/1.1 200 OK\r\nContent-Length: 20\r\n\r\n01234567890123456789",
            None,
        );
        let borigin = format!("http://127.0.0.1:{bport}");
        let bclient = Client::new(&[&borigin])
            .unwrap()
            .allow_private_ips(true)
            .with_max_response_bytes(10);
        let berr = bclient
            .send(&OutboundRequest {
                method: "GET".into(),
                url: format!("{borigin}/big"),
                headers: vec![],
                body: vec![],
            })
            .unwrap_err();
        assert_eq!(berr.code, "too_large");

        // 5. Slow response hits `timeout`.
        let tport = spawn_once(
            b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok",
            Some(Duration::from_millis(300)),
        );
        let torigin = format!("http://127.0.0.1:{tport}");
        let tclient = Client::new(&[&torigin])
            .unwrap()
            .allow_private_ips(true)
            .with_timeout(Duration::from_millis(80));
        let terr = tclient
            .send(&OutboundRequest {
                method: "GET".into(),
                url: format!("{torigin}/slow"),
                headers: vec![],
                body: vec![],
            })
            .unwrap_err();
        assert_eq!(terr.code, "timeout");
    }

    #[test]
    fn deadline_is_not_overrun_across_multiple_read_phases() {
        // Server delays headers by 150ms, then stalls indefinitely on body. With a 250ms budget,
        // DeadlineStream must shorten SO_RCVTIMEO to ~100ms for the body read instead of waiting
        // another full 250ms.
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        thread::spawn(move || {
            if let Ok((mut stream, _)) = listener.accept() {
                let mut req_buf = [0u8; 4096];
                let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
                let _ = stream.read(&mut req_buf);
                thread::sleep(Duration::from_millis(150));
                let _ = stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n");
                let _ = stream.flush();
                thread::sleep(Duration::from_secs(2));
            }
        });

        let origin = format!("http://127.0.0.1:{port}");
        let client = Client::new(&[&origin])
            .unwrap()
            .allow_private_ips(true)
            .with_timeout(Duration::from_millis(250));
        let started = Instant::now();
        let err = client
            .send(&OutboundRequest {
                method: "GET".into(),
                url: format!("{origin}/stall"),
                headers: vec![],
                body: vec![],
            })
            .unwrap_err();
        let elapsed = started.elapsed();
        assert_eq!(err.code, "timeout");
        assert!(
            elapsed < Duration::from_millis(380),
            "deadline overran across phases: {elapsed:?}"
        );
    }

    #[test]
    fn read_eof_body_rejects_unexpected_eof_as_network_error() {
        struct TruncatedTls {
            sent: bool,
        }
        impl Read for TruncatedTls {
            fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
                if !self.sent {
                    self.sent = true;
                    buf[..4].copy_from_slice(b"part");
                    Ok(4)
                } else {
                    Err(io::Error::new(
                        io::ErrorKind::UnexpectedEof,
                        "peer closed connection without sending TLS close_notify",
                    ))
                }
            }
        }

        let mut reader = TruncatedTls { sent: false };
        let err = read_eof_body(
            &mut reader,
            b"",
            Instant::now() + Duration::from_secs(1),
            1024,
        )
        .unwrap_err();
        assert_eq!(err.code, "network");
    }

    #[test]
    fn multiple_outbound_calls_share_incoming_request_deadline() {
        // Each upstream response takes 120ms, well below the client's 5s per-call timeout.
        // Under a 180ms incoming request deadline, the first call succeeds and the second is
        // cut off by the remaining budget instead of getting another full 5s.
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        thread::spawn(move || {
            for _ in 0..2 {
                if let Ok((mut stream, _)) = listener.accept() {
                    let mut req_buf = [0u8; 4096];
                    let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
                    let _ = stream.read(&mut req_buf);
                    thread::sleep(Duration::from_millis(120));
                    let _ = stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
                    let _ = stream.flush();
                }
            }
        });

        let origin = format!("http://127.0.0.1:{port}");
        let client = Client::new(&[&origin])
            .unwrap()
            .allow_private_ips(true)
            .with_timeout(Duration::from_secs(5));
        let req = OutboundRequest {
            method: "GET".into(),
            url: format!("{origin}/slow"),
            headers: vec![],
            body: vec![],
        };
        let started = Instant::now();
        let second_err = punk_server::with_request_deadline(Duration::from_millis(180), || {
            let first = client.send(&req).expect("first call fits in budget");
            assert_eq!(first.status, 200);
            client.send(&req).unwrap_err()
        });
        let elapsed = started.elapsed();
        assert_eq!(second_err.code, "timeout");
        assert!(
            elapsed < Duration::from_millis(400),
            "second outbound call overran incoming request deadline: {elapsed:?}"
        );
    }

    fn spawn_redirect(location: &str) -> u16 {
        let reply =
            format!("HTTP/1.1 302 Found\r\nLocation: {location}\r\nContent-Length: 0\r\n\r\n");
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        thread::spawn(move || {
            if let Ok((mut stream, _)) = listener.accept() {
                let mut req_buf = [0u8; 4096];
                let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
                let _ = stream.read(&mut req_buf);
                let _ = stream.write_all(reply.as_bytes());
                let _ = stream.flush();
            }
        });
        port
    }

    #[test]
    fn always_blocked_ip_covers_metadata_link_local_and_qemu_secret_channel() {
        for blocked in [
            "169.254.169.254",
            "169.254.0.1",
            "169.254.255.254",
            "::ffff:169.254.169.254",
            "::ffff:169.254.0.1",
            "::ffff:10.0.2.100",
            "64:ff9b::169.254.169.254",
            "64:ff9b::169.254.0.1",
            "64:ff9b::10.0.2.100",
            "64:ff9b:1::169.254.169.254",
            "64:ff9b:1::10.0.2.100",
            "::ffff:0:169.254.169.254",
            "::169.254.169.254",
            "2002:a9fe:a9fe::",
            "::ffff:0:10.0.2.100",
            "::10.0.2.100",
            "2002:0a00:0264::",
            "fe80::1",
            "febf:ffff::1",
            "10.0.2.100",
        ] {
            let ip: IpAddr = blocked.parse().unwrap();
            assert!(
                is_always_blocked_ip(ip),
                "expected {blocked} to be always blocked"
            );
            assert!(is_blocked_ip(ip), "expected {blocked} to be blocked");
        }

        for private_or_loopback in [
            "127.0.0.1",
            "::1",
            "10.1.2.3",
            "10.0.2.2",
            "10.0.2.99",
            "10.0.2.101",
            "172.16.0.1",
            "192.168.1.1",
            "::ffff:10.1.2.3",
            "::ffff:192.168.1.1",
            "64:ff9b::10.1.2.3",
            "fc00::1",
            "fd12:3456::1",
        ] {
            let ip: IpAddr = private_or_loopback.parse().unwrap();
            assert!(
                !is_always_blocked_ip(ip),
                "expected {private_or_loopback} not to be always blocked"
            );
            assert!(
                is_blocked_ip(ip),
                "expected {private_or_loopback} to remain blocked by default"
            );
        }
    }

    #[test]
    fn allow_private_ips_still_blocks_metadata_link_local_and_qemu_secret_channel() {
        let dns_origin = parse_origin("http://internal.example").unwrap();
        let private_ip: IpAddr = "10.1.2.3".parse().unwrap();

        for (raw_origin, raw_ip) in [
            ("http://169.254.169.254", "169.254.169.254"),
            ("http://169.254.0.1", "169.254.0.1"),
            ("http://[::ffff:169.254.169.254]", "::ffff:169.254.169.254"),
            ("http://[::ffff:10.0.2.100]", "::ffff:10.0.2.100"),
            (
                "http://[64:ff9b::169.254.169.254]",
                "64:ff9b::169.254.169.254",
            ),
            ("http://[64:ff9b::10.0.2.100]", "64:ff9b::10.0.2.100"),
            ("http://[fe80::1]", "fe80::1"),
            ("http://10.0.2.100", "10.0.2.100"),
        ] {
            let client = Client::new(&[raw_origin]).unwrap().allow_private_ips(true);
            let err = client
                .send(&OutboundRequest {
                    method: "GET".into(),
                    url: format!("{raw_origin}/latest/meta-data/"),
                    headers: vec![],
                    body: vec![],
                })
                .unwrap_err();
            assert_eq!(err.code, "ssrf", "expected ssrf for {raw_origin}: {err:?}");

            // Mixed DNS resolution containing both a private IP and a metadata/link-local IP
            // must also fail closed when allow_private_ips(true) is set.
            let blocked_ip: IpAddr = raw_ip.parse().unwrap();
            let dns_err = client
                .validate_addrs(
                    &dns_origin,
                    &[
                        SocketAddr::new(private_ip, 80),
                        SocketAddr::new(blocked_ip, 80),
                    ],
                )
                .unwrap_err();
            assert_eq!(
                dns_err.code, "ssrf",
                "expected ssrf for mixed DNS containing {raw_ip}: {dns_err:?}"
            );
        }
    }

    #[test]
    fn allow_private_ips_blocks_redirects_into_metadata_link_local_and_qemu_secret_channel() {
        for (target_origin, location) in [
            (
                "http://169.254.169.254",
                "http://169.254.169.254/latest/meta-data/",
            ),
            (
                "http://[::ffff:169.254.169.254]",
                "http://[::ffff:169.254.169.254]/latest/meta-data/",
            ),
            (
                "http://[64:ff9b::169.254.169.254]",
                "http://[64:ff9b::169.254.169.254]/latest/meta-data/",
            ),
            ("http://[fe80::1]", "http://[fe80::1]/"),
            ("http://10.0.2.100", "http://10.0.2.100/secrets"),
            (
                "http://[::ffff:10.0.2.100]",
                "http://[::ffff:10.0.2.100]/secrets",
            ),
            (
                "http://[64:ff9b::10.0.2.100]",
                "http://[64:ff9b::10.0.2.100]/secrets",
            ),
        ] {
            let rport = spawn_redirect(location);
            let rorigin = format!("http://127.0.0.1:{rport}");
            let client = Client::new(&[&rorigin, target_origin])
                .unwrap()
                .allow_private_ips(true);

            // Hop 1: 302 redirect is returned verbatim (not followed automatically).
            let rresp = client
                .send(&OutboundRequest {
                    method: "GET".into(),
                    url: format!("{rorigin}/redir"),
                    headers: vec![],
                    body: vec![],
                })
                .unwrap();
            assert_eq!(rresp.status, 302);
            let redirect_url = rresp
                .headers
                .iter()
                .find(|(k, _)| k == "location")
                .map(|(_, v)| v.as_str())
                .unwrap();
            assert_eq!(redirect_url, location);

            // Hop 2: even with both origins explicitly allowed and allow_private_ips(true),
            // following the redirect target fails with `ssrf`.
            let err = client
                .send(&OutboundRequest {
                    method: "GET".into(),
                    url: redirect_url.to_owned(),
                    headers: vec![],
                    body: vec![],
                })
                .unwrap_err();
            assert_eq!(
                err.code, "ssrf",
                "expected ssrf following redirect to {location}: {err:?}"
            );
        }

        // Redirect into an allowed private/loopback target still works when allow_private_ips(true).
        let ok_port = spawn_once(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok", None);
        let ok_origin = format!("http://127.0.0.1:{ok_port}");
        let ok_location = format!("{ok_origin}/done");
        let rport = spawn_redirect(&ok_location);
        let rorigin = format!("http://127.0.0.1:{rport}");
        let client = Client::new(&[&rorigin, &ok_origin])
            .unwrap()
            .allow_private_ips(true);
        let rresp = client
            .send(&OutboundRequest {
                method: "GET".into(),
                url: format!("{rorigin}/redir"),
                headers: vec![],
                body: vec![],
            })
            .unwrap();
        assert_eq!(rresp.status, 302);
        let follow_resp = client
            .send(&OutboundRequest {
                method: "GET".into(),
                url: ok_location,
                headers: vec![],
                body: vec![],
            })
            .unwrap();
        assert_eq!(follow_resp.status, 200);
        assert_eq!(follow_resp.body, b"ok");
    }

    #[test]
    fn allow_private_ips_allows_other_private_addresses() {
        let origin = parse_origin("https://internal.example").unwrap();
        let permissive = Client::new(&["https://internal.example"])
            .unwrap()
            .allow_private_ips(true);
        let strict = Client::new(&["https://internal.example"]).unwrap();

        for raw_ip in [
            "10.1.2.3",
            "10.0.2.2",
            "192.168.1.42",
            "172.16.0.10",
            "127.0.0.1",
            "::1",
            "fd12:3456::1",
        ] {
            let ip: IpAddr = raw_ip.parse().unwrap();
            let addrs = [SocketAddr::new(ip, 443)];
            permissive
                .validate_addrs(&origin, &addrs)
                .unwrap_or_else(|e| {
                    panic!("expected {raw_ip} with allow_private_ips(true): {e:?}")
                });
            let err = strict.validate_addrs(&origin, &addrs).unwrap_err();
            assert_eq!(
                err.code, "ssrf",
                "expected strict client to reject {raw_ip}: {err:?}"
            );
        }
    }
}
