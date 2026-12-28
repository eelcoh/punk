//! Startup HTTP secret loader for Hermit unikernels (ADR 0026).
//!
//! Secrets are never passed on Hermit's kernel command line (`-append`). Instead, the launcher (or
//! VMM metadata service) sets `PUNK_SECRETS_URL` to a flat JSON object (`{"NAME": "value", ...}`)
//! served once over HTTP/1.1:
//! - QEMU (`unikernel.sh` + `libexec/punk-secrets`): `http://10.0.2.100/...`
//! - Firecracker MMDS v2: `http://169.254.169.254/...` (`PUT /latest/api/token` then `GET`)
//!
//! Because Hermit 0.13.2 defines `SO_RCVTIMEO`/`SO_SNDTIMEO` without implementing them in
//! `setsockopt` and ignores `O_NONBLOCK` inside `TcpStream::connect`, `connect` is bounded via a
//! helper thread and `mpsc::sync_channel::recv_timeout`, while write/read/EOF drain use
//! non-blocking polling against a shared monotonic deadline.

use std::collections::BTreeMap;
use std::fmt;
use std::io::{ErrorKind, Read, Write};
use std::net::{Ipv4Addr, SocketAddr, TcpStream};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};

use crate::Settings;
use crate::capabilities::Json;

/// Environment variable pointing to the startup HTTP secret bundle.
pub const SECRETS_URL_ENV: &str = "PUNK_SECRETS_URL";

/// Secret environment keys that must never appear on Hermit's kernel command line (`-append`).
pub const FORBIDDEN_ENV_KEYS: &[&str] = &[
    "DATABASE_URL",
    "DATABASE_OWNER_URL",
    "DATABASE_CLIENT_KEY",
    "MONGO_URL",
    "OTEL_EXPORTER_OTLP_HEADERS",
];

const MAX_HEADER_BYTES: usize = 16 * 1024;
const MAX_BODY_BYTES: usize = 64 * 1024;
const MAX_TOKEN_BYTES: usize = 4 * 1024;
const MAX_ERROR_DRAIN_BYTES: usize = 64 * 1024;
const FETCH_TIMEOUT: Duration = Duration::from_secs(5);
const ERROR_DRAIN_TIMEOUT: Duration = Duration::from_millis(250);

/// Secrets loaded once at startup from `PUNK_SECRETS_URL`.
///
/// Its `Debug` implementation prints only key names, never values.
#[derive(Clone, Default)]
pub struct HermitSecrets {
    values: BTreeMap<String, String>,
}

impl fmt::Debug for HermitSecrets {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_list().entries(self.values.keys()).finish()
    }
}

impl HermitSecrets {
    /// Rejects secrets passed on `-append`, then loads the secret bundle from `PUNK_SECRETS_URL`.
    ///
    /// When `require_channel` is `false` and `setting_names` is empty (an HTTP-only server with
    /// no declared `SETTINGS`), an unset `PUNK_SECRETS_URL` yields an empty bundle cleanly.
    ///
    /// After a fetch it prints the microVM contract's "secrets loaded" line, so the runtime
    /// clears MMDS right away (ADR 0020, amendment "one runtime in the app binary").
    pub fn load(require_channel: bool, setting_names: &[&str]) -> Result<Self, String> {
        let secrets = load_with_env(require_channel, setting_names, read_process_env, fetch_url)?;
        if read_process_env(SECRETS_URL_ENV).is_some() {
            crate::microvm::guest::secrets_loaded();
        }
        Ok(secrets)
    }

    /// Returns a required secret value or an error naming only the missing key.
    pub fn require(&self, name: &str) -> Result<&str, String> {
        self.get(name)
            .ok_or_else(|| format!("{name} is missing from the secret bundle"))
    }

    /// Returns a secret value if present in the bundle.
    pub fn get(&self, name: &str) -> Option<&str> {
        self.values.get(name).map(String::as_str)
    }

    /// Returns `true` if `name` is present in the bundle.
    pub fn contains(&self, name: &str) -> bool {
        self.values.contains_key(name)
    }

    /// Builds app [`Settings`] from the bundle for the keys listed in `names`, plus non-secret
    /// CLI arguments from the process.
    pub fn settings(&self, names: &[&str]) -> std::io::Result<Settings> {
        self.settings_with_args(names, std::env::args_os().skip(1))
    }

    fn settings_with_args(
        &self,
        names: &[&str],
        args: impl IntoIterator<Item = std::ffi::OsString>,
    ) -> std::io::Result<Settings> {
        let mut settings = Settings::new();
        for &name in names {
            if let Some(value) = self.values.get(name) {
                settings = settings.set(name, value);
            }
        }
        settings.with_args(args)
    }
}

fn read_process_env(key: &str) -> Option<Result<String, ()>> {
    std::env::var_os(key).map(|raw| raw.into_string().map_err(|_| ()))
}

fn load_with_env<E, F>(
    require_channel: bool,
    setting_names: &[&str],
    env_lookup: E,
    fetcher: F,
) -> Result<HermitSecrets, String>
where
    E: Fn(&str) -> Option<Result<String, ()>>,
    F: FnOnce(&str) -> Result<BTreeMap<String, String>, String>,
{
    for &key in FORBIDDEN_ENV_KEYS {
        if env_lookup(key).is_some() {
            return Err(format!(
                "{key} must not be passed on Hermit's kernel command line (-append); pass it through {SECRETS_URL_ENV} (or run unikernel.sh)"
            ));
        }
    }
    for &key in setting_names {
        if env_lookup(key).is_some() {
            return Err(format!(
                "{key} must not be passed on Hermit's kernel command line (-append); pass it through {SECRETS_URL_ENV} (or run unikernel.sh)"
            ));
        }
    }

    match env_lookup(SECRETS_URL_ENV) {
        None => {
            if require_channel || !setting_names.is_empty() {
                Err(format!(
                    "{SECRETS_URL_ENV} is not set; pass secrets over the Hermit secret channel (or run unikernel.sh)"
                ))
            } else {
                Ok(HermitSecrets::default())
            }
        }
        Some(Err(())) => Err(format!("{SECRETS_URL_ENV} is not valid UTF-8")),
        Some(Ok(url)) => Ok(HermitSecrets {
            values: fetcher(&url)?,
        }),
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ChannelMode {
    Direct,
    MmdsV2,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct SecretsTarget {
    ip: Ipv4Addr,
    port: u16,
    host_header: String,
    path: String,
    mode: ChannelMode,
}

impl SecretsTarget {
    fn socket_addr(&self) -> SocketAddr {
        SocketAddr::from((self.ip, self.port))
    }
}

fn parse_secrets_url(url: &str) -> Result<SecretsTarget, String> {
    if url.is_empty() {
        return Err(format!("{SECRETS_URL_ENV} must not be empty"));
    }
    if url
        .bytes()
        .any(|b| !(0x21..=0x7e).contains(&b) || b == b'#')
    {
        return Err(format!("{SECRETS_URL_ENV} contains invalid characters"));
    }

    let (scheme, rest) = url.split_once("://").ok_or_else(|| {
        format!("{SECRETS_URL_ENV}: must use http:// for 10.0.2.100 or 169.254.169.254")
    })?;
    if scheme.eq_ignore_ascii_case("https") {
        return Err(format!(
            "{SECRETS_URL_ENV}: https:// secret stores are not supported yet; use http://10.0.2.100/... (QEMU) or http://169.254.169.254/... (Firecracker MMDS)"
        ));
    }
    if !scheme.eq_ignore_ascii_case("http") {
        return Err(format!(
            "{SECRETS_URL_ENV}: must use http:// for 10.0.2.100 or 169.254.169.254"
        ));
    }

    let (authority, path) = match rest.find('/') {
        Some(idx) => (&rest[..idx], &rest[idx..]),
        None => (rest, "/"),
    };
    if authority.is_empty()
        || authority
            .bytes()
            .any(|b| matches!(b, b'@' | b'[' | b']' | b'?'))
    {
        return Err(format!(
            "{SECRETS_URL_ENV}: plaintext http:// is only allowed for 10.0.2.100 or 169.254.169.254"
        ));
    }

    let (host, port) = match authority.split_once(':') {
        Some((h, port_str)) => {
            if port_str.is_empty() || !port_str.bytes().all(|b| b.is_ascii_digit()) {
                return Err(format!("{SECRETS_URL_ENV}: invalid port"));
            }
            let port: u16 = port_str
                .parse()
                .map_err(|_| format!("{SECRETS_URL_ENV}: invalid port"))?;
            if port == 0 {
                return Err(format!("{SECRETS_URL_ENV}: invalid port"));
            }
            (h, port)
        }
        None => (authority, 80),
    };

    let (ip, mode) = match host {
        "10.0.2.100" => (Ipv4Addr::new(10, 0, 2, 100), ChannelMode::Direct),
        "169.254.169.254" => (Ipv4Addr::new(169, 254, 169, 254), ChannelMode::MmdsV2),
        _ => {
            return Err(format!(
                "{SECRETS_URL_ENV}: plaintext http:// is only allowed for 10.0.2.100 or 169.254.169.254"
            ));
        }
    };

    let host_header = if port == 80 {
        host.to_owned()
    } else {
        format!("{host}:{port}")
    };

    Ok(SecretsTarget {
        ip,
        port,
        host_header,
        path: path.to_owned(),
        mode,
    })
}

fn fetch_url(url: &str) -> Result<BTreeMap<String, String>, String> {
    let target = parse_secrets_url(url)?;
    fetch_target_with_timeout(target.socket_addr(), &target, FETCH_TIMEOUT)
}

fn fetch_target_with_timeout(
    connect_addr: SocketAddr,
    target: &SecretsTarget,
    timeout: Duration,
) -> Result<BTreeMap<String, String>, String> {
    let deadline = Instant::now() + timeout;
    let body = match target.mode {
        ChannelMode::Direct => {
            let req = format!(
                "GET {} HTTP/1.1\r\nHost: {}\r\nConnection: close\r\n\r\n",
                target.path, target.host_header
            );
            http_request(
                connect_addr,
                req.as_bytes(),
                MAX_BODY_BYTES,
                deadline,
                PeerClose::Wait,
            )?
        }
        ChannelMode::MmdsV2 => {
            let token_req = format!(
                "PUT /latest/api/token HTTP/1.1\r\nHost: {}\r\nX-metadata-token-ttl-seconds: 60\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                target.host_header
            );
            let token_bytes = http_request(
                connect_addr,
                token_req.as_bytes(),
                MAX_TOKEN_BYTES,
                deadline,
                PeerClose::DontWait,
            )?;
            let token = validate_mmds_token(&token_bytes)?;
            let secrets_req = format!(
                "GET {} HTTP/1.1\r\nHost: {}\r\nX-metadata-token: {}\r\nConnection: close\r\n\r\n",
                target.path, target.host_header, token
            );
            http_request(
                connect_addr,
                secrets_req.as_bytes(),
                MAX_BODY_BYTES,
                deadline,
                PeerClose::DontWait,
            )?
        }
    };
    parse_bundle(&body)
}

fn validate_mmds_token(token_bytes: &[u8]) -> Result<&str, String> {
    if token_bytes.is_empty() || !token_bytes.bytes_are_ascii_graphic() {
        return Err("secret channel: invalid MMDS v2 session token".into());
    }
    std::str::from_utf8(token_bytes)
        .map_err(|_| "secret channel: invalid MMDS v2 session token".to_owned())
}

trait ByteSliceAsciiExt {
    fn bytes_are_ascii_graphic(&self) -> bool;
}

impl ByteSliceAsciiExt for [u8] {
    fn bytes_are_ascii_graphic(&self) -> bool {
        self.iter().all(u8::is_ascii_graphic)
    }
}

fn connect_deadline(addr: SocketAddr, deadline: Instant) -> Result<TcpStream, String> {
    let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
        return Err("secret channel: request timed out before connect".into());
    };
    let (tx, rx) = mpsc::sync_channel(1);
    thread::spawn(move || {
        let _ = tx.send(TcpStream::connect(addr));
    });
    let stream = match rx.recv_timeout(remaining) {
        Ok(Ok(stream)) => stream,
        Ok(Err(err)) => return Err(format!("secret channel: connect failed ({})", err.kind())),
        Err(_) => return Err("secret channel: connect timed out".into()),
    };
    stream
        .set_nonblocking(true)
        .map_err(|err| format!("secret channel: set_nonblocking failed ({})", err.kind()))?;
    Ok(stream)
}

fn write_all_deadline(
    stream: &mut TcpStream,
    mut data: &[u8],
    deadline: Instant,
) -> Result<(), String> {
    while !data.is_empty() {
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Err("secret channel: write timed out".into());
        }
        match stream.write(data) {
            Ok(0) => return Err("secret channel: EOF during write".into()),
            Ok(n) => data = &data[n..],
            Err(err) if matches!(err.kind(), ErrorKind::WouldBlock | ErrorKind::Interrupted) => {
                thread::sleep(remaining.min(Duration::from_millis(2)));
            }
            Err(err) => return Err(format!("secret channel: write failed ({})", err.kind())),
        }
    }
    Ok(())
}

fn read_chunk_deadline(
    stream: &mut TcpStream,
    buf: &mut [u8],
    deadline: Instant,
) -> Result<usize, String> {
    loop {
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Err("secret channel: read timed out".into());
        }
        match stream.read(buf) {
            Ok(n) => return Ok(n),
            Err(err) if matches!(err.kind(), ErrorKind::WouldBlock | ErrorKind::Interrupted) => {
                thread::sleep(remaining.min(Duration::from_millis(2)));
            }
            Err(err) => return Err(format!("secret channel: read failed ({})", err.kind())),
        }
    }
}

fn drain_error_stream(stream: &mut TcpStream, deadline: Instant) {
    let mut drained = 0usize;
    let mut buf = [0u8; 1024];
    while drained < MAX_ERROR_DRAIN_BYTES {
        match read_chunk_deadline(stream, &mut buf, deadline) {
            Ok(0) | Err(_) => break,
            Ok(n) => drained += n,
        }
    }
}

fn find_header_end(raw: &[u8]) -> Option<usize> {
    raw.windows(4).position(|w| w == b"\r\n\r\n")
}

fn parse_status_code(status_line: &str) -> Result<u16, String> {
    let rest = status_line
        .strip_prefix("HTTP/1.1 ")
        .or_else(|| status_line.strip_prefix("HTTP/1.0 "))
        .ok_or_else(|| "secret channel: invalid HTTP status line".to_owned())?;
    if rest.len() < 3 || !rest.as_bytes()[..3].iter().all(u8::is_ascii_digit) {
        return Err("secret channel: invalid HTTP status line".into());
    }
    if rest.len() > 3 && rest.as_bytes()[3] != b' ' {
        return Err("secret channel: invalid HTTP status line".into());
    }
    rest[..3]
        .parse()
        .map_err(|_| "secret channel: invalid HTTP status line".to_owned())
}

/// Whether to wait for the server to close the connection after the body.
#[derive(Clone, Copy, PartialEq, Eq)]
enum PeerClose {
    /// QEMU's one-shot helper closes; waiting avoids a SLIRP teardown race on Hermit 0.13.2.
    Wait,
    /// Firecracker's MMDS keeps the connection open: waiting would only time out.
    DontWait,
}

fn http_request(
    addr: SocketAddr,
    request_bytes: &[u8],
    max_body_bytes: usize,
    deadline: Instant,
    peer_close: PeerClose,
) -> Result<Vec<u8>, String> {
    let mut stream = connect_deadline(addr, deadline)?;
    write_all_deadline(&mut stream, request_bytes, deadline)?;

    let mut raw = Vec::new();
    let mut read_buf = [0u8; 512];
    let sep = loop {
        let n = read_chunk_deadline(&mut stream, &mut read_buf, deadline)?;
        if n == 0 {
            return Err("secret channel: EOF before HTTP headers".into());
        }
        raw.extend_from_slice(&read_buf[..n]);
        if let Some(pos) = find_header_end(&raw) {
            if pos + 4 > MAX_HEADER_BYTES {
                return Err("secret channel: HTTP headers exceed 16 KiB limit".into());
            }
            break pos;
        }
        if raw.len() >= MAX_HEADER_BYTES {
            return Err("secret channel: HTTP headers exceed 16 KiB limit".into());
        }
    };

    let head = std::str::from_utf8(&raw[..sep])
        .map_err(|_| "secret channel: HTTP headers are not UTF-8".to_owned())?;
    let mut lines = head.split("\r\n");
    let status_line = lines
        .next()
        .ok_or_else(|| "secret channel: empty HTTP response".to_owned())?;
    if status_line.bytes().any(|b| b == b'\r' || b == b'\n') {
        return Err("secret channel: malformed HTTP status line".into());
    }
    let status_code = parse_status_code(status_line)?;

    let mut content_len: Option<usize> = None;
    let mut chunked_or_te = false;
    for line in lines {
        if line.is_empty() || line.bytes().any(|b| b == b'\r' || b == b'\n') {
            return Err("secret channel: malformed HTTP header".into());
        }
        let (name, value) = line
            .split_once(':')
            .ok_or_else(|| "secret channel: malformed HTTP header".to_owned())?;
        if name.is_empty() || name.bytes().any(|b| b == b' ' || b == b'\t') {
            return Err("secret channel: malformed HTTP header".into());
        }
        if name.eq_ignore_ascii_case("transfer-encoding") {
            chunked_or_te = true;
        } else if name.eq_ignore_ascii_case("content-length") {
            if content_len.is_some() {
                return Err("secret channel: duplicate Content-Length header".into());
            }
            let trimmed = value.trim_matches(|c| c == ' ' || c == '\t');
            if trimmed.is_empty() || !trimmed.bytes().all(|b| b.is_ascii_digit()) {
                return Err("secret channel: invalid Content-Length header".into());
            }
            let len: usize = trimmed
                .parse()
                .map_err(|_| "secret channel: invalid Content-Length header".to_owned())?;
            content_len = Some(len);
        }
    }

    if status_code != 200 {
        let drain_deadline = deadline.min(Instant::now() + ERROR_DRAIN_TIMEOUT);
        drain_error_stream(&mut stream, drain_deadline);
        return Err(format!("secret channel: HTTP status {status_code}"));
    }
    if chunked_or_te {
        return Err("secret channel: Transfer-Encoding is not supported".into());
    }
    let content_len =
        content_len.ok_or_else(|| "secret channel: missing Content-Length header".to_owned())?;
    if content_len > max_body_bytes {
        return Err(format!(
            "secret channel: Content-Length {content_len} exceeds {} byte limit",
            max_body_bytes
        ));
    }

    let initial = &raw[sep + 4..];
    if initial.len() > content_len {
        return Err("secret channel: response body exceeded Content-Length".into());
    }
    let mut body = Vec::with_capacity(content_len);
    body.extend_from_slice(initial);
    drop(raw);

    let mut body_buf = [0u8; 4096];
    while body.len() < content_len {
        let take = (content_len - body.len()).min(body_buf.len());
        let n = read_chunk_deadline(&mut stream, &mut body_buf[..take], deadline)?;
        if n == 0 {
            return Err("secret channel: EOF before Content-Length bytes received".into());
        }
        body.extend_from_slice(&body_buf[..n]);
    }

    // Wait for peer EOF (`Ok(0)`) before dropping `TcpStream` so Hermit 0.13.2's `sys_close()`
    // does not race QEMU SLIRP teardown waiting for TCP close. MMDS never closes.
    if peer_close == PeerClose::Wait
        && read_chunk_deadline(&mut stream, &mut body_buf, deadline)? != 0
    {
        return Err("secret channel: unexpected trailing bytes after Content-Length".into());
    }

    Ok(body)
}

fn parse_bundle(bytes: &[u8]) -> Result<BTreeMap<String, String>, String> {
    let text = std::str::from_utf8(bytes)
        .map_err(|_| "secret channel: response body is not valid UTF-8".to_owned())?;
    let parsed = Json::parse(text)
        .map_err(|_| "secret channel: response body is not valid JSON".to_owned())?;
    let Json::Object(fields) = parsed else {
        return Err("secret channel: expected a JSON object".into());
    };
    let mut map = BTreeMap::new();
    for (key, value) in fields {
        if key.is_empty() {
            return Err("secret channel: empty key in secret bundle".into());
        }
        let Json::String(s) = value else {
            return Err(format!(
                "secret channel: value for '{}' must be a string",
                ambit_roc_abi::sanitize_log(&key)
            ));
        };
        if map.insert(key.clone(), s).is_some() {
            return Err(format!(
                "secret channel: duplicate key '{}'",
                ambit_roc_abi::sanitize_log(&key)
            ));
        }
    }
    Ok(map)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;

    fn spawn_scripted_server<F>(handler: F) -> (SocketAddr, thread::JoinHandle<()>)
    where
        F: FnOnce(TcpStream) + Send + 'static,
    {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback");
        let addr = listener.local_addr().expect("local addr");
        let handle = thread::spawn(move || {
            let (stream, _) = listener.accept().expect("accept");
            handler(stream);
        });
        (addr, handle)
    }

    fn read_http_req(stream: &mut TcpStream) -> String {
        let mut req = Vec::new();
        let mut buf = [0u8; 512];
        while !req.windows(4).any(|w| w == b"\r\n\r\n") {
            let n = stream.read(&mut buf).expect("read request");
            assert!(n > 0, "unexpected EOF before request headers");
            req.extend_from_slice(&buf[..n]);
        }
        String::from_utf8(req).expect("utf8 request")
    }

    #[test]
    fn direct_fetch_populates_secrets_settings_and_redacts_debug() {
        let body = br#"{"DATABASE_URL":"postgres://user:super-secret-pw@10.0.2.2/app","API_KEY":"key value with spaces\nand \"quotes\"","DATABASE_CLIENT_KEY":"-----BEGIN PRIVATE KEY-----\nabc\n-----END PRIVATE KEY-----\n","OTEL_EXPORTER_OTLP_HEADERS":"Authorization=collector-private-token"}"#;
        let (addr, srv) = spawn_scripted_server(move |mut stream| {
            let req = read_http_req(&mut stream);
            assert!(req.starts_with("GET /secrets HTTP/1.1\r\n"));
            assert!(req.contains("\r\nHost: 10.0.2.100\r\n"));
            let hdr = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            stream.write_all(hdr.as_bytes()).unwrap();
            stream.write_all(body).unwrap();
        });

        let target = parse_secrets_url("http://10.0.2.100/secrets").expect("valid URL");
        assert_eq!(target.mode, ChannelMode::Direct);
        let map =
            fetch_target_with_timeout(addr, &target, Duration::from_secs(2)).expect("fetch bundle");
        let secrets = HermitSecrets { values: map };

        assert_eq!(
            secrets.require("DATABASE_URL").unwrap(),
            "postgres://user:super-secret-pw@10.0.2.2/app"
        );
        assert_eq!(
            secrets.require("API_KEY").unwrap(),
            "key value with spaces\nand \"quotes\""
        );
        assert!(secrets.contains("DATABASE_CLIENT_KEY"));
        assert!(
            secrets
                .require("MISSING_KEY")
                .unwrap_err()
                .contains("MISSING_KEY")
        );

        let debug_str = format!("{secrets:?}");
        assert!(debug_str.contains("API_KEY"));
        assert!(!debug_str.contains("super-secret-pw"));
        assert!(!debug_str.contains("quotes"));
        assert!(!debug_str.contains("collector-private-token"));
        let telemetry = crate::telemetry_config::Config::from_sources(
            "fixture-app",
            |key| {
                (key == crate::telemetry_config::ENDPOINT)
                    .then(|| Ok("https://collector.test".into()))
            },
            || {
                secrets
                    .get(crate::telemetry_config::HEADERS)
                    .map(|value| Ok(value.to_owned()))
            },
        )
        .unwrap()
        .unwrap();
        telemetry.authorize(|_, headers, _| {
            assert_eq!(headers, "Authorization=collector-private-token");
        });

        let settings = secrets
            .settings_with_args(
                &["API_KEY", "OPTIONAL_UNSET"],
                [std::ffi::OsString::from("--port=8080")],
            )
            .unwrap();
        let names: Vec<&str> = settings.names().collect();
        assert_eq!(names, vec!["API_KEY"]);
        let settings_dbg = format!("{settings:?}");
        assert!(!settings_dbg.contains("quotes"));
        assert!(!settings_dbg.contains("collector-private-token"));

        srv.join().unwrap();
    }

    #[test]
    fn mmds_v2_exchanges_token_and_fetches_bundle() {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback");
        let addr = listener.local_addr().expect("local addr");
        let srv = thread::spawn(move || {
            let (mut s1, _) = listener.accept().unwrap();
            let req1 = read_http_req(&mut s1);
            assert!(req1.starts_with("PUT /latest/api/token HTTP/1.1\r\n"));
            assert!(req1.contains("\r\nHost: 169.254.169.254:8081\r\n"));
            assert!(req1.contains("\r\nX-metadata-token-ttl-seconds: 60\r\n"));
            let tok = b"mmds-tok-secret-99";
            let r1 = format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                tok.len()
            );
            s1.write_all(r1.as_bytes()).unwrap();
            s1.write_all(tok).unwrap();
            // Firecracker's MMDS keeps both connections open: the client must not wait
            // for EOF (held until the fetch is done).

            let (mut s2, _) = listener.accept().unwrap();
            let req2 = read_http_req(&mut s2);
            assert!(req2.starts_with("GET /latest/meta-data/punk-secrets HTTP/1.1\r\n"));
            assert!(req2.contains("\r\nX-metadata-token: mmds-tok-secret-99\r\n"));
            let body = br#"{"MONGO_URL":"mongodb://10.0.2.2:27017/"}"#;
            let r2 = format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            s2.write_all(r2.as_bytes()).unwrap();
            s2.write_all(body).unwrap();
            (s1, s2)
        });

        let target = parse_secrets_url("http://169.254.169.254:8081/latest/meta-data/punk-secrets")
            .expect("valid MMDS URL");
        assert_eq!(target.mode, ChannelMode::MmdsV2);
        let map =
            fetch_target_with_timeout(addr, &target, Duration::from_secs(2)).expect("fetch MMDS");
        assert_eq!(
            map.get("MONGO_URL").map(String::as_str),
            Some("mongodb://10.0.2.2:27017/")
        );
        drop(srv.join().unwrap());
    }

    #[test]
    fn mmds_v2_rejects_bad_token_without_leaking_token_bytes() {
        let secret_tok = "tok-leak-sentinel-xyz";
        let (addr, srv) = spawn_scripted_server(move |mut stream| {
            let _ = read_http_req(&mut stream);
            let bad_body = format!("bad {secret_tok}\n");
            let hdr = format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                bad_body.len()
            );
            stream.write_all(hdr.as_bytes()).unwrap();
            stream.write_all(bad_body.as_bytes()).unwrap();
        });

        let target = parse_secrets_url("http://169.254.169.254/latest/meta-data/punk-secrets")
            .expect("valid MMDS URL");
        let err = fetch_target_with_timeout(addr, &target, Duration::from_secs(2)).unwrap_err();
        assert!(!err.contains(secret_tok));
        srv.join().unwrap();
    }

    #[test]
    fn plaintext_allowlist_enforces_only_qemu_and_mmds_addresses() {
        assert_eq!(
            parse_secrets_url("http://10.0.2.100/secrets").unwrap().ip,
            Ipv4Addr::new(10, 0, 2, 100)
        );
        assert_eq!(
            parse_secrets_url("http://10.0.2.100:8080/secrets")
                .unwrap()
                .port,
            8080
        );
        assert_eq!(
            parse_secrets_url("http://169.254.169.254/latest/meta-data/punk-secrets")
                .unwrap()
                .mode,
            ChannelMode::MmdsV2
        );

        let bad_urls = [
            "http://127.0.0.1/secrets-sentinel",
            "http://10.0.2.2/secrets-sentinel",
            "http://169.254.169.253/secrets-sentinel",
            "http://example.com/secrets-sentinel",
            "http://10.0.2.100@evil.test/secrets-sentinel",
            "http://[::ffff:10.0.2.100]/secrets-sentinel",
            "https://secrets.example.com/secrets-sentinel",
            "ftp://10.0.2.100/secrets-sentinel",
            "http://10.0.2.100/secrets\r\nEvil: 1",
            "http://10.0.2.100:0/secrets-sentinel",
            "http://10.0.2.100?token=secrets-sentinel",
            "",
        ];
        for bad in bad_urls {
            let err = parse_secrets_url(bad).unwrap_err();
            assert!(
                !err.contains("secrets-sentinel"),
                "error leaked URL segment for {bad:?}: {err}"
            );
        }
    }

    #[test]
    fn rejects_oversized_headers_while_streaming() {
        let (addr, srv) = spawn_scripted_server(move |mut stream| {
            let _ = read_http_req(&mut stream);
            let _ = stream.write_all(b"HTTP/1.1 200 OK\r\nX-Pad: ");
            let chunk = [b'a'; 1024];
            for _ in 0..24 {
                if stream.write_all(&chunk).is_err() {
                    break;
                }
            }
        });
        let target = parse_secrets_url("http://10.0.2.100/secrets").unwrap();
        let err = fetch_target_with_timeout(addr, &target, Duration::from_secs(2)).unwrap_err();
        assert!(err.contains("16 KiB"), "got: {err}");
        srv.join().unwrap();
    }

    #[test]
    fn rejects_content_length_over_64_kib_before_body() {
        let (addr, srv) = spawn_scripted_server(move |mut stream| {
            let _ = read_http_req(&mut stream);
            let _ = stream.write_all(
                b"HTTP/1.1 200 OK\r\nContent-Length: 65537\r\nConnection: close\r\n\r\n",
            );
        });
        let target = parse_secrets_url("http://10.0.2.100/secrets").unwrap();
        let err = fetch_target_with_timeout(addr, &target, Duration::from_secs(2)).unwrap_err();
        assert!(err.contains("65537"), "got: {err}");
        assert!(err.contains("65536"), "got: {err}");
        srv.join().unwrap();
    }

    #[test]
    fn rejects_trailing_bytes_after_content_length_in_first_segment_or_drain() {
        let (addr1, srv1) = spawn_scripted_server(move |mut stream| {
            let _ = read_http_req(&mut stream);
            let _ = stream.write_all(
                b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}EXTRA",
            );
        });
        let target = parse_secrets_url("http://10.0.2.100/secrets").unwrap();
        let err1 = fetch_target_with_timeout(addr1, &target, Duration::from_secs(2)).unwrap_err();
        assert!(err1.contains("exceeded Content-Length"), "got: {err1}");
        srv1.join().unwrap();

        let (addr2, srv2) = spawn_scripted_server(move |mut stream| {
            let _ = read_http_req(&mut stream);
            let _ = stream
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}");
            stream.flush().unwrap();
            thread::sleep(Duration::from_millis(20));
            let _ = stream.write_all(b"Z");
        });
        let err2 = fetch_target_with_timeout(addr2, &target, Duration::from_secs(2)).unwrap_err();
        assert!(err2.contains("trailing bytes"), "got: {err2}");
        srv2.join().unwrap();
    }

    #[test]
    fn rejects_premature_eof_missing_duplicate_length_and_transfer_encoding() {
        let target = parse_secrets_url("http://10.0.2.100/secrets").unwrap();

        let (addr1, srv1) = spawn_scripted_server(move |mut stream| {
            let _ = read_http_req(&mut stream);
            let _ = stream
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 10\r\nConnection: close\r\n\r\n{}");
        });
        let err1 = fetch_target_with_timeout(addr1, &target, Duration::from_secs(2)).unwrap_err();
        assert!(err1.contains("EOF before Content-Length"), "got: {err1}");
        srv1.join().unwrap();

        let (addr2, srv2) = spawn_scripted_server(move |mut stream| {
            let _ = read_http_req(&mut stream);
            let _ = stream.write_all(b"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n{}");
        });
        let err2 = fetch_target_with_timeout(addr2, &target, Duration::from_secs(2)).unwrap_err();
        assert!(err2.contains("missing Content-Length"), "got: {err2}");
        srv2.join().unwrap();

        let (addr3, srv3) = spawn_scripted_server(move |mut stream| {
            let _ = read_http_req(&mut stream);
            let _ = stream
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\n{}");
        });
        let err3 = fetch_target_with_timeout(addr3, &target, Duration::from_secs(2)).unwrap_err();
        assert!(err3.contains("duplicate Content-Length"), "got: {err3}");
        srv3.join().unwrap();

        let (addr4, srv4) = spawn_scripted_server(move |mut stream| {
            let _ = read_http_req(&mut stream);
            let _ = stream.write_all(
                b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 2\r\n\r\n{}",
            );
        });
        let err4 = fetch_target_with_timeout(addr4, &target, Duration::from_secs(2)).unwrap_err();
        assert!(err4.contains("Transfer-Encoding"), "got: {err4}");
        srv4.join().unwrap();
    }

    #[test]
    fn enforces_deadline_on_stalled_headers_stalled_eof_and_expired_connect() {
        let target = parse_secrets_url("http://10.0.2.100/secrets").unwrap();

        let err0 =
            fetch_target_with_timeout("127.0.0.1:1".parse().unwrap(), &target, Duration::ZERO)
                .unwrap_err();
        assert!(err0.contains("timed out"), "got: {err0}");

        let (addr1, srv1) = spawn_scripted_server(move |mut stream| {
            let _ = read_http_req(&mut stream);
            thread::sleep(Duration::from_millis(350));
        });
        let err1 =
            fetch_target_with_timeout(addr1, &target, Duration::from_millis(120)).unwrap_err();
        assert!(err1.contains("timed out"), "got: {err1}");
        srv1.join().unwrap();

        let (addr2, srv2) = spawn_scripted_server(move |mut stream| {
            let _ = read_http_req(&mut stream);
            let _ = stream
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}");
            // Keep socket open without sending FIN until deadline triggers.
            thread::sleep(Duration::from_millis(350));
        });
        let err2 =
            fetch_target_with_timeout(addr2, &target, Duration::from_millis(120)).unwrap_err();
        assert!(err2.contains("timed out"), "got: {err2}");
        srv2.join().unwrap();
    }

    #[test]
    fn non_200_status_fails_closed_without_leaking_body() {
        let secret_sentinel = "SECRET-SENTINEL-NEVER-PRINT";
        let (addr, srv) = spawn_scripted_server(move |mut stream| {
            let _ = read_http_req(&mut stream);
            let body = format!("error payload {secret_sentinel}");
            let hdr = format!(
                "HTTP/1.1 410 Gone {secret_sentinel}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            let _ = stream.write_all(hdr.as_bytes());
            let _ = stream.write_all(body.as_bytes());
        });
        let target = parse_secrets_url("http://10.0.2.100/secrets").unwrap();
        let err = fetch_target_with_timeout(addr, &target, Duration::from_secs(2)).unwrap_err();
        assert!(err.contains("HTTP status 410"), "got: {err}");
        assert!(
            !err.contains(secret_sentinel),
            "error leaked body/reason: {err}"
        );
        srv.join().unwrap();
    }

    #[test]
    fn json_validation_rejects_duplicates_bad_shapes_and_never_leaks_values() {
        let s1 = "secret-one-xyz";
        let s2 = "secret-two-abc";

        let dup = format!(r#"{{"API_KEY":"{s1}","API_KEY":"{s2}"}}"#);
        let dup_err = parse_bundle(dup.as_bytes()).unwrap_err();
        assert!(
            dup_err.contains("duplicate key 'API_KEY'"),
            "got: {dup_err}"
        );
        assert!(!dup_err.contains(s1));
        assert!(!dup_err.contains(s2));

        let non_str = format!(r#"{{"API_KEY":123,"OTHER":"{s1}"}}"#);
        let non_str_err = parse_bundle(non_str.as_bytes()).unwrap_err();
        assert!(
            non_str_err.contains("value for 'API_KEY' must be a string"),
            "got: {non_str_err}"
        );
        assert!(!non_str_err.contains(s1));

        let non_obj = format!(r#"["{s1}"]"#);
        let non_obj_err = parse_bundle(non_obj.as_bytes()).unwrap_err();
        assert!(
            non_obj_err.contains("expected a JSON object"),
            "got: {non_obj_err}"
        );
        assert!(!non_obj_err.contains(s1));

        let bad_json = format!(r#"{{"API_KEY":"{s1}""#);
        let bad_json_err = parse_bundle(bad_json.as_bytes()).unwrap_err();
        assert!(
            bad_json_err.contains("not valid JSON"),
            "got: {bad_json_err}"
        );
        assert!(!bad_json_err.contains(s1));

        let empty_key = format!(r#"{{"":"{s1}"}}"#);
        let empty_key_err = parse_bundle(empty_key.as_bytes()).unwrap_err();
        assert!(empty_key_err.contains("empty key"), "got: {empty_key_err}");
        assert!(!empty_key_err.contains(s1));
    }

    #[test]
    fn load_with_env_rejects_append_secrets_and_enforces_missing_url_rules() {
        for &forbidden in FORBIDDEN_ENV_KEYS {
            let err = load_with_env(
                true,
                &[],
                |k| match k {
                    x if x == forbidden => Some(Ok("leak-value".to_owned())),
                    SECRETS_URL_ENV => Some(Ok("http://10.0.2.100/secrets".to_owned())),
                    _ => None,
                },
                |_| unreachable!("fetcher must not run when -append holds secrets"),
            )
            .unwrap_err();
            assert!(err.contains(forbidden), "got: {err}");
            assert!(
                err.contains("must not be passed on Hermit's kernel command line"),
                "got: {err}"
            );
            assert!(!err.contains("leak-value"));
        }

        let setting_err = load_with_env(
            false,
            &["JWT_KEY"],
            |k| match k {
                "JWT_KEY" => Some(Err(())),
                _ => None,
            },
            |_| unreachable!("fetcher must not run when SETTINGS key is in env"),
        )
        .unwrap_err();
        assert!(setting_err.contains("JWT_KEY"), "got: {setting_err}");

        let missing_db = load_with_env(true, &[], |_| None, |_| unreachable!()).unwrap_err();
        assert!(missing_db.contains(SECRETS_URL_ENV), "got: {missing_db}");

        let missing_settings =
            load_with_env(false, &["API_KEY"], |_| None, |_| unreachable!()).unwrap_err();
        assert!(
            missing_settings.contains(SECRETS_URL_ENV),
            "got: {missing_settings}"
        );

        let http_only_ok = load_with_env(false, &[], |_| None, |_| unreachable!()).unwrap();
        assert!(http_only_ok.values.is_empty());
    }
}
