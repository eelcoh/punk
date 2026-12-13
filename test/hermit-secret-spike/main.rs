//! Minimal Hermit 0.13.2 guest used to measure the startup HTTP secret channel
//! proposed in ADR 0026 (QEMU `guestfwd` + one-shot Unix socket).
//!
//! Fetches `PUNK_SECRETS_URL` with a bounded connect/read deadline (via
//! `O_NONBLOCK` + monotonic clock, since Hermit 0.13.2 does not implement
//! `SO_RCVTIMEO`) and enforces a 64 KiB cap while reading, then probes the same
//! URL a second time to confirm one-shot revocation (`410 Gone`). Never prints
//! secret values.

use hermit as _;
use std::io::{ErrorKind, Read, Write};
use std::net::TcpStream;
use std::process::ExitCode;
use std::thread;
use std::time::{Duration, Instant};

const MAX_HEADER_BYTES: usize = 16 * 1024;
const MAX_BODY_BYTES: usize = 64 * 1024;
const FETCH_TIMEOUT: Duration = Duration::from_secs(5);

fn write_all_deadline(stream: &mut TcpStream, mut data: &[u8], deadline: Instant) -> Result<(), String> {
    while !data.is_empty() {
        if Instant::now() >= deadline {
            return Err("write timeout".into());
        }
        match stream.write(data) {
            Ok(0) => return Err("EOF during write".into()),
            Ok(n) => data = &data[n..],
            Err(e) if e.kind() == ErrorKind::WouldBlock || e.kind() == ErrorKind::Interrupted => {
                thread::sleep(Duration::from_millis(2));
            }
            Err(e) => return Err(format!("write error: {e}")),
        }
    }
    Ok(())
}

fn read_chunk_deadline(stream: &mut TcpStream, buf: &mut [u8], deadline: Instant) -> Result<usize, String> {
    loop {
        if Instant::now() >= deadline {
            return Err("read timeout".into());
        }
        match stream.read(buf) {
            Ok(n) => return Ok(n),
            Err(e) if e.kind() == ErrorKind::WouldBlock || e.kind() == ErrorKind::Interrupted => {
                thread::sleep(Duration::from_millis(2));
            }
            Err(e) => return Err(format!("read error: {e}")),
        }
    }
}

fn connect_deadline(addr: &str, deadline: Instant) -> Result<TcpStream, String> {
    let remaining = deadline
        .checked_duration_since(Instant::now())
        .ok_or_else(|| "connect timeout".to_owned())?;
    let owned = addr.to_owned();
    let (tx, rx) = std::sync::mpsc::sync_channel(1);
    thread::spawn(move || {
        let _ = tx.send(TcpStream::connect(&owned));
    });
    match rx.recv_timeout(remaining) {
        Ok(Ok(stream)) => Ok(stream),
        Ok(Err(e)) => Err(format!("connect {addr}: {e}")),
        Err(_) => Err(format!("connect {addr}: timeout")),
    }
}

fn fetch(addr: &str, path: &str) -> Result<(String, Vec<u8>), String> {
    let deadline = Instant::now() + FETCH_TIMEOUT;
    let mut stream = connect_deadline(addr, deadline)?;
    stream
        .set_nonblocking(true)
        .map_err(|e| format!("set_nonblocking: {e}"))?;

    let req = format!("GET {path} HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n\r\n");
    write_all_deadline(&mut stream, req.as_bytes(), deadline)?;

    let mut raw = Vec::new();
    let mut buf = [0u8; 512];
    let sep = loop {
        let n = read_chunk_deadline(&mut stream, &mut buf, deadline)?;
        if n == 0 {
            return Err("EOF before HTTP headers".into());
        }
        raw.extend_from_slice(&buf[..n]);
        if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
            break pos;
        }
        if raw.len() > MAX_HEADER_BYTES {
            return Err("HTTP headers exceed 16 KiB cap".into());
        }
    };

    let head = std::str::from_utf8(&raw[..sep])
        .map_err(|_| "non-UTF8 HTTP headers")?
        .to_owned();
    let status = head.lines().next().unwrap_or("").to_owned();
    let content_len: usize = head
        .lines()
        .find_map(|line| {
            let (k, v) = line.split_once(':')?;
            k.eq_ignore_ascii_case("content-length")
                .then(|| v.trim().parse().ok())
                .flatten()
        })
        .ok_or_else(|| "missing Content-Length header".to_owned())?;
    if content_len > MAX_BODY_BYTES {
        return Err(format!("Content-Length {content_len} exceeds 64 KiB cap"));
    }

    let mut body = raw[sep + 4..].to_vec();
    if body.len() > content_len {
        return Err("response body exceeded Content-Length".into());
    }
    while body.len() < content_len {
        let remaining = content_len - body.len();
        let take = remaining.min(buf.len());
        let n = read_chunk_deadline(&mut stream, &mut buf[..take], deadline)?;
        if n == 0 {
            return Err("EOF before Content-Length bytes received".into());
        }
        body.extend_from_slice(&buf[..n]);
    }
    // Wait for the server's `Connection: close` FIN before dropping `stream`:
    // Hermit 0.13.2's `sys_close()` blocks until smoltcp leaves active TCP
    // states, which can hang under QEMU SLIRP `guestfwd` if the guest closes
    // before observing the peer's FIN.
    loop {
        match read_chunk_deadline(&mut stream, &mut buf, deadline) {
            Ok(0) => break,
            Ok(_) => return Err("unexpected trailing bytes after Content-Length".into()),
            Err(e) => return Err(e),
        }
    }
    Ok((status, body))
}

fn main() -> ExitCode {
    let url = match std::env::var("PUNK_SECRETS_URL") {
        Ok(u) => u,
        Err(_) => {
            eprintln!("spike: PUNK_SECRETS_URL is not set");
            return ExitCode::FAILURE;
        }
    };
    let rest = match url.strip_prefix("http://") {
        Some(r) => r,
        None => {
            eprintln!("spike: expected http:// URL");
            return ExitCode::FAILURE;
        }
    };
    let (host, path) = rest
        .split_once('/')
        .map(|(h, p)| (h, format!("/{p}")))
        .unwrap_or((rest, "/".to_owned()));
    let addr = if host.contains(':') {
        host.to_owned()
    } else {
        format!("{host}:80")
    };

    let t0 = Instant::now();
    let (status, body_bytes) = match fetch(&addr, &path) {
        Ok(r) => r,
        Err(e) => {
            eprintln!("spike: first fetch failed: {e}");
            return ExitCode::FAILURE;
        }
    };
    let fetch_ms = t0.elapsed().as_secs_f64() * 1000.0;

    let body = match std::str::from_utf8(&body_bytes) {
        Ok(s) => s,
        Err(_) => {
            eprintln!("spike: response body is not UTF-8");
            return ExitCode::FAILURE;
        }
    };
    let ok = status.starts_with("HTTP/1.1 200")
        && body.contains("\"DATABASE_URL\"")
        && body.contains("\"DATABASE_OWNER_URL\"")
        && body.contains("\"DATABASE_CLIENT_KEY\"")
        && body.contains("BEGIN PRIVATE KEY")
        && body.contains("\"API_KEY\"");

    let second = if std::env::var("SKIP_SECOND").as_deref() == Ok("1") {
        "skipped".to_owned()
    } else {
        match fetch(&addr, &path) {
            Ok((s, b)) => format!("status=\"{s}\" bytes={}", b.len()),
            Err(e) => format!("err=\"{e}\""),
        }
    };

    println!(
        "spike: ok={ok} status=\"{status}\" body_bytes={} fetch_ms={fetch_ms:.2} second=({second})",
        body.len()
    );
    if ok && (second == "skipped" || second.contains("410 Gone")) {
        ExitCode::SUCCESS
    } else {
        ExitCode::FAILURE
    }
}
