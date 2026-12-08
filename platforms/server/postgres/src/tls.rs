//! TLS to Postgres, with rustls: the connection string says whether, and the certificate of the
//! server is always checked.
//!
//! - `sslmode=disable` is a connection without TLS: for a database on the same machine or a
//!   private network.
//! - `sslmode=prefer` is TLS when the server has it, else without.
//! - `sslmode=require`, `verify-ca` and `verify-full` are TLS or no connection.
//! - Without `sslmode`, a database on this machine (`localhost`, a loopback address or a Unix
//!   socket) is `disable`, since nothing crosses a network (and such a database often has a
//!   certificate of its own making, as Debian's does), and any other is `require`: a connection
//!   over a network is not quietly without TLS.
//!
//! In each mode with TLS the server's certificate must be valid for its host name and signed by
//! a certificate authority punk trusts, also with `require` (where libpq checks nothing). Those
//! are the authorities of Mozilla's list (`webpki-roots`, built in, so an image without
//! `/etc/ssl` works), the ones in the PEM file `sslrootcert=<file>` names (a cloud's own
//! authority, or yours), or the PEM certificate(s) in `DATABASE_CA` (base64-encoded, for
//! environments without a filesystem such as Hermit, or Linux). When `sslrootcert` or
//! `DATABASE_CA` is set it replaces Mozilla's list rather than adding to it; setting both is an
//! error at startup.

use std::sync::Arc;

use postgres::config::{Host, SslMode};
use punk_server::DbError;
use rustls::RootCertStore;
use rustls::pki_types::CertificateDer;
use rustls::pki_types::pem::PemObject;
use tokio_postgres_rustls::MakeRustlsConnect;

/// A connection string read for a pool or an owner: the settings `postgres` knows, and what
/// TLS needs.
pub(crate) struct Settings {
    pub config: postgres::Config,
    pub tls: MakeRustlsConnect,
}

/// Optional custom root CA source that replaces Mozilla's bundled roots.
pub(crate) enum CustomCa<'a> {
    /// Base64-encoded PEM certificate(s) from the `DATABASE_CA` environment variable.
    Base64Pem(&'a str),
    /// Plain PEM certificate(s), e.g. embedded into a Hermit unikernel image at build time.
    Pem(&'a [u8]),
}

/// Reads `url` (`postgres://...` or `host=... user=...`), with the TLS settings above.
pub(crate) fn settings(url: &str) -> Result<Settings, DbError> {
    settings_with_custom_ca(url, None)
}

/// Reads `url` together with an optional `DATABASE_CA` value (base64-encoded PEM certificates).
/// Setting both `sslrootcert` in `url` and `ca_b64` is an error.
pub(crate) fn settings_with_ca(url: &str, ca_b64: Option<&str>) -> Result<Settings, DbError> {
    settings_with_custom_ca(url, ca_b64.map(CustomCa::Base64Pem))
}

/// Reads `url` together with optional plain PEM certificate(s) (for example embedded in a Hermit
/// unikernel image at build time). Setting both `sslrootcert` in `url` and `ca_pem` is an error.
pub(crate) fn settings_with_ca_pem(url: &str, ca_pem: Option<&[u8]>) -> Result<Settings, DbError> {
    settings_with_custom_ca(url, ca_pem.map(CustomCa::Pem))
}

fn settings_with_custom_ca(url: &str, custom: Option<CustomCa<'_>>) -> Result<Settings, DbError> {
    let (url, mode, root_cert) = take_tls_options(url)?;
    if root_cert.is_some() && custom.is_some() {
        return Err(DbError::new(
            "08000",
            "both sslrootcert and DATABASE_CA are set: use one or the other",
        ));
    }
    let mut config: postgres::Config = url.parse().map_err(|e: postgres::Error| {
        DbError::new("08000", format!("bad connection string: {e}"))
    })?;
    match mode.as_deref() {
        None if is_local(&config) => config.ssl_mode(SslMode::Disable),
        None | Some("require" | "verify-ca" | "verify-full") => config.ssl_mode(SslMode::Require),
        Some("prefer") => config.ssl_mode(SslMode::Prefer),
        Some("disable") => config.ssl_mode(SslMode::Disable),
        Some(other) => {
            return Err(DbError::new(
                "08000",
                format!(
                    "bad connection string: sslmode={other} (give disable, prefer, require, verify-ca or verify-full)"
                ),
            ));
        }
    };
    let tls = connector_with_custom_ca(root_cert.as_deref(), custom)?;
    Ok(Settings { config, tls })
}

/// A connector that checks certificates against `root_cert` (a PEM file), or Mozilla's list.
pub(crate) fn connector(root_cert: Option<&str>) -> Result<MakeRustlsConnect, DbError> {
    connector_with_custom_ca(root_cert, None)
}

fn connector_with_custom_ca(
    root_cert: Option<&str>,
    custom: Option<CustomCa<'_>>,
) -> Result<MakeRustlsConnect, DbError> {
    let roots = root_store_with_custom_ca(root_cert, custom)?;
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let config = rustls::ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .map_err(|e| DbError::new("08000", format!("TLS: {e}")))?
        .with_root_certificates(roots)
        .with_no_client_auth();
    Ok(MakeRustlsConnect::new(config))
}

fn root_store_with_custom_ca(
    root_cert: Option<&str>,
    custom: Option<CustomCa<'_>>,
) -> Result<RootCertStore, DbError> {
    let mut roots = RootCertStore::empty();
    match (root_cert, custom) {
        (Some(_), Some(_)) => {
            return Err(DbError::new(
                "08000",
                "both sslrootcert and DATABASE_CA are set: use one or the other",
            ));
        }
        (None, Some(CustomCa::Base64Pem(b64))) => {
            let pem = decode_base64_ca(b64)?;
            load_pem_certs(&pem, &mut roots)?;
        }
        (None, Some(CustomCa::Pem(pem))) => {
            load_pem_certs(pem, &mut roots)?;
        }
        (None | Some("system"), None) => {
            roots.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
        }
        (Some(file), None) => {
            let bad = |e: &dyn std::fmt::Display| {
                DbError::new("08000", format!("sslrootcert={file}: {e}"))
            };
            let certs = CertificateDer::pem_file_iter(file)
                .map_err(|e| bad(&e))?
                .collect::<Result<Vec<_>, _>>()
                .map_err(|e| bad(&e))?;
            if certs.is_empty() {
                return Err(bad(&"no certificate in the file"));
            }
            for cert in certs {
                roots.add(cert).map_err(|e| bad(&e))?;
            }
        }
    }
    Ok(roots)
}

fn load_pem_certs(pem: &[u8], roots: &mut RootCertStore) -> Result<(), DbError> {
    let certs = CertificateDer::pem_slice_iter(pem)
        .collect::<Result<Vec<_>, _>>()
        .map_err(|_| DbError::new("08000", "DATABASE_CA: could not parse PEM certificate(s)"))?;
    if certs.is_empty() {
        return Err(DbError::new(
            "08000",
            "DATABASE_CA: no PEM certificate found",
        ));
    }
    for cert in certs {
        roots
            .add(cert)
            .map_err(|e| DbError::new("08000", format!("DATABASE_CA: {e}")))?;
    }
    Ok(())
}

/// Decodes standard RFC 4648 base64 (ignoring ASCII whitespace) without echoing the input in
/// errors so certificate material is never logged.
fn decode_base64_ca(input: &str) -> Result<Vec<u8>, DbError> {
    let clean: Vec<u8> = input.bytes().filter(|b| !b.is_ascii_whitespace()).collect();
    if clean.is_empty() {
        return Err(DbError::new("08000", "DATABASE_CA is empty"));
    }
    if !clean.len().is_multiple_of(4) {
        return Err(DbError::new("08000", "DATABASE_CA: invalid base64"));
    }
    let val = |b: u8| -> Option<u8> {
        match b {
            b'A'..=b'Z' => Some(b - b'A'),
            b'a'..=b'z' => Some(b - b'a' + 26),
            b'0'..=b'9' => Some(b - b'0' + 52),
            b'+' => Some(62),
            b'/' => Some(63),
            _ => None,
        }
    };
    let mut out = Vec::with_capacity(clean.len() / 4 * 3);
    for (idx, chunk) in clean.chunks_exact(4).enumerate() {
        let is_last = idx + 1 == clean.len() / 4;
        let a =
            val(chunk[0]).ok_or_else(|| DbError::new("08000", "DATABASE_CA: invalid base64"))?;
        let b =
            val(chunk[1]).ok_or_else(|| DbError::new("08000", "DATABASE_CA: invalid base64"))?;
        match (chunk[2], chunk[3]) {
            (b'=', b'=') if is_last => {
                if (b & 0x0f) != 0 {
                    return Err(DbError::new("08000", "DATABASE_CA: invalid base64"));
                }
                out.push((a << 2) | (b >> 4));
            }
            (c_byte, b'=') if is_last => {
                let c = val(c_byte)
                    .ok_or_else(|| DbError::new("08000", "DATABASE_CA: invalid base64"))?;
                if (c & 0x03) != 0 {
                    return Err(DbError::new("08000", "DATABASE_CA: invalid base64"));
                }
                out.push((a << 2) | (b >> 4));
                out.push((b << 4) | (c >> 2));
            }
            (c_byte, d_byte) => {
                let c = val(c_byte)
                    .ok_or_else(|| DbError::new("08000", "DATABASE_CA: invalid base64"))?;
                let d = val(d_byte)
                    .ok_or_else(|| DbError::new("08000", "DATABASE_CA: invalid base64"))?;
                out.push((a << 2) | (b >> 4));
                out.push((b << 4) | (c >> 2));
                out.push((c << 6) | d);
            }
        }
    }
    Ok(out)
}

/// Whether each host of the connection string is this machine.
fn is_local(config: &postgres::Config) -> bool {
    config.get_hosts().iter().all(|host| match host {
        #[cfg(unix)]
        Host::Unix(_) => true,
        Host::Tcp(name) => {
            name == "localhost"
                || name
                    .trim_start_matches('[')
                    .trim_end_matches(']')
                    .parse::<std::net::IpAddr>()
                    .is_ok_and(|ip| ip.is_loopback())
        }
    })
}

/// `url` without `sslmode` and `sslrootcert` (the `postgres` crate doesn't know `verify-ca`,
/// `verify-full` or `sslrootcert`), and their values.
fn take_tls_options(url: &str) -> Result<(String, Option<String>, Option<String>), DbError> {
    let mut mode = None;
    let mut root_cert = None;
    let mut take = |key: &str, value: String| match key {
        "sslmode" => {
            mode = Some(value);
            true
        }
        "sslrootcert" => {
            root_cert = Some(value);
            true
        }
        _ => false,
    };
    let rest = if url.contains("://") {
        // postgres://user@host/db?sslmode=require&sslrootcert=/ca.pem
        match url.split_once('?') {
            None => url.to_owned(),
            Some((base, query)) => {
                let kept: Vec<&str> = query
                    .split('&')
                    .filter(|pair| {
                        let (key, value) = pair.split_once('=').unwrap_or((pair, ""));
                        !take(key, percent_decode(value))
                    })
                    .collect();
                if kept.is_empty() {
                    base.to_owned()
                } else {
                    format!("{base}?{}", kept.join("&"))
                }
            }
        }
    } else {
        // host=db.example.com user=app sslmode=verify-full sslrootcert=/ca.pem
        let mut kept = Vec::new();
        for word in url.split_whitespace() {
            match word.split_once('=') {
                Some((key, value)) if !value.starts_with('\'') && take(key, value.to_owned()) => {}
                _ => kept.push(word),
            }
        }
        kept.join(" ")
    };
    Ok((rest, mode, root_cert))
}

/// `%2F` and the like as the bytes they stand for (a file name in a URL).
fn percent_decode(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        let hex = |b: u8| (b as char).to_digit(16);
        if bytes[i] == b'%'
            && let (Some(Some(hi)), Some(Some(lo))) = (
                bytes.get(i + 1).map(|&b| hex(b)),
                bytes.get(i + 2).map(|&b| hex(b)),
            )
        {
            out.push((hi * 16 + lo) as u8);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mode(url: &str) -> SslMode {
        settings(url).unwrap().config.get_ssl_mode()
    }

    #[test]
    fn a_database_elsewhere_needs_tls() {
        assert_eq!(
            mode("postgres://app@db.example.com/notes"),
            SslMode::Require
        );
        assert_eq!(mode("host=10.0.0.5 user=app"), SslMode::Require);
    }

    #[test]
    fn a_database_here_goes_without() {
        assert_eq!(mode("postgres://app@localhost/notes"), SslMode::Disable);
        assert_eq!(mode("postgres://app@127.0.0.1/notes"), SslMode::Disable);
        assert_eq!(mode("host=/var/run/postgresql user=app"), SslMode::Disable);
    }

    #[test]
    fn the_connection_string_decides() {
        assert_eq!(
            mode("postgres://app@db/notes?sslmode=disable"),
            SslMode::Disable
        );
        assert_eq!(
            mode("postgres://app@localhost/notes?sslmode=require"),
            SslMode::Require
        );
        assert_eq!(
            mode("postgres://app@db/notes?sslmode=verify-full&connect_timeout=3"),
            SslMode::Require
        );
        assert_eq!(mode("host=db user=app sslmode=verify-ca"), SslMode::Require);
        assert!(settings("postgres://app@db/notes?sslmode=sometimes").is_err());
    }

    #[test]
    fn the_other_options_stay() {
        let (url, mode, root) = take_tls_options(
            "postgres://app@db/notes?sslmode=verify-full&sslrootcert=%2Fca.pem&application_name=x",
        )
        .unwrap();
        assert_eq!(url, "postgres://app@db/notes?application_name=x");
        assert_eq!(mode.as_deref(), Some("verify-full"));
        assert_eq!(root.as_deref(), Some("/ca.pem"));
        let config: postgres::Config = url.parse().unwrap();
        assert_eq!(config.get_application_name(), Some("x"));
    }

    #[test]
    fn a_missing_root_certificate_is_an_error() {
        let Err(e) = settings("postgres://app@db/notes?sslrootcert=/nothing/here.pem") else {
            panic!("expected an error");
        };
        assert!(
            e.message.contains("sslrootcert=/nothing/here.pem"),
            "{}",
            e.message
        );
    }

    #[test]
    fn both_sslrootcert_and_database_ca_is_an_error() {
        for url in [
            "postgres://app@db/notes?sslrootcert=/ca.pem",
            "postgres://app@db/notes?sslrootcert=system",
            "postgres://app@db/notes?sslmode=disable&sslrootcert=/ca.pem",
        ] {
            let Err(e) = settings_with_ca(url, Some("AAAA")) else {
                panic!("expected an error for {url}");
            };
            assert_eq!(e.code, "08000");
            assert!(
                e.message.contains("sslrootcert") && e.message.contains("DATABASE_CA"),
                "{}",
                e.message
            );
        }
    }

    #[test]
    fn invalid_database_ca_fails_without_echoing_input() {
        let secret_marker = "TOP_SECRET_CA_PAYLOAD_12345";
        let Err(e) = settings_with_ca("postgres://app@db/notes", Some(secret_marker)) else {
            panic!("expected invalid base64 error");
        };
        assert_eq!(e.code, "08000");
        assert!(e.message.contains("DATABASE_CA"), "{}", e.message);
        assert!(!e.message.contains(secret_marker), "{}", e.message);

        let Err(empty) = settings_with_ca("postgres://app@db/notes", Some("   \n\t ")) else {
            panic!("expected empty DATABASE_CA error");
        };
        assert!(empty.message.contains("DATABASE_CA is empty"));

        // Valid base64 ("hello world") that contains no PEM certificate.
        let Err(no_pem) = settings_with_ca("postgres://app@db/notes", Some("aGVsbG8gd29ybGQ="))
        else {
            panic!("expected missing PEM error");
        };
        assert!(
            no_pem.message.contains("no PEM certificate"),
            "{}",
            no_pem.message
        );
    }

    #[test]
    fn base64_decoder_handles_padding_and_whitespace() {
        assert_eq!(decode_base64_ca("Zg==").unwrap(), b"f");
        assert_eq!(decode_base64_ca("Zm8=").unwrap(), b"fo");
        assert_eq!(decode_base64_ca("Zm9v").unwrap(), b"foo");
        assert_eq!(decode_base64_ca("  Zm9v\nYmFy \r\n").unwrap(), b"foobar");
        // Reject non-canonical padding bits and misplaced padding.
        assert!(decode_base64_ca("Zh==").is_err());
        assert!(decode_base64_ca("Zm9=").is_err());
        assert!(decode_base64_ca("Zg==Zm9v").is_err());
        assert!(decode_base64_ca("abc").is_err());
    }

    #[test]
    fn database_ca_replaces_bundled_roots() {
        // Throwaway public self-signed test CA certificate (no private key exists anywhere).
        const TEST_CA_B64: &str = concat!(
            "LS0tLS1CRUdJTiBDRVJUSUZJQ0FURS0tLS0tCk1JSUJqakNDQVRPZ0F3SUJBZ0lVRnhSVXNKTEJ5TjdQVzhyeENuSlBjaWZjQmtrd0NnWUlLb1pJemowRUF3SXcK",
            "SERFYU1CZ0dBMVVFQXd3UmNIVnVheTExYm1sMExYUmxjM1F0WTJFd0hoY05Nall4TWpBNE1UQXhPVEUxV2hjTgpNell4TWpBMU1UQXhPVEUxV2pBY01Sb3dHQVlE",
            "VlFRRERCRndkVzVyTFhWdWFYUXRkR1Z6ZEMxallUQlpNQk1HCkJ5cUdTTTQ5QWdFR0NDcUdTTTQ5QXdFSEEwSUFCT29tdWdKS1FzcXdnaVp2Ymtvek5uOHMxVm9m",
            "Wlgxam9GdUUKbERtMkJQYU53dlpQcXRMVVYwSjJKQzdnd29YdzM0THpUOGd3VmdHV05Pck5xZE1VU1g2alV6QlJNQjBHQTFVZApEZ1FXQkJSMFlLd0dkeXFSYTNl",
            "M0dKUHZnazVXOGk2bkhqQWZCZ05WSFNNRUdEQVdnQlIwWUt3R2R5cVJhM2UzCkdKUHZnazVXOGk2bkhqQVBCZ05WSFJNQkFmOEVCVEFEQVFIL01Bb0dDQ3FHU000",
            "OUJBTUNBMGtBTUVZQ0lRQ1kKV1loRlhEY25Xc3ExSWxQNmpPZjI2M0h0eWRxSkZYbnRJb1lpR01yNTJ3SWhBUHlGbUVFa21NUDd1OWFuL1cwNgpWdTFrK2dST1RR",
            "S215cXo1NTJJaVlYUm4KLS0tLS1FTkQgQ0VSVElGSUNBVEUtLS0tLQo=",
        );

        let bundled = root_store_with_custom_ca(None, None).unwrap();
        assert!(bundled.len() > 100);

        let custom =
            root_store_with_custom_ca(None, Some(CustomCa::Base64Pem(TEST_CA_B64))).unwrap();
        assert_eq!(custom.len(), 1);

        // Whitespace-wrapped base64 and full settings_with_ca path work.
        let wrapped = format!("  {}\n  {}\r\n", &TEST_CA_B64[..40], &TEST_CA_B64[40..]);
        assert!(settings_with_ca("postgres://app@db.example.com/notes", Some(&wrapped)).is_ok());

        // Plain PEM bytes (as embedded into a Hermit image) also replace bundled roots and reject
        // being combined with sslrootcert or empty input.
        let pem = decode_base64_ca(TEST_CA_B64).unwrap();
        let custom_pem = root_store_with_custom_ca(None, Some(CustomCa::Pem(&pem))).unwrap();
        assert_eq!(custom_pem.len(), 1);
        assert!(settings_with_ca_pem("postgres://app@db.example.com/notes", Some(&pem)).is_ok());
        assert!(
            settings_with_ca_pem(
                "postgres://app@db.example.com/notes?sslrootcert=/ca.pem",
                Some(&pem)
            )
            .is_err()
        );
        let empty_pem = settings_with_ca_pem("postgres://app@db.example.com/notes", Some(b""))
            .err()
            .unwrap();
        assert!(empty_pem.message.contains("no PEM certificate"));

        // Multi-certificate PEM bundle loads every certificate and still replaces bundled roots.
        let mut two_pems = pem.clone();
        two_pems.extend_from_slice(&pem);
        let two_b64 = crate::tests::encode_base64(&two_pems);
        let custom_two =
            root_store_with_custom_ca(None, Some(CustomCa::Base64Pem(&two_b64))).unwrap();
        assert_eq!(custom_two.len(), 2);
        let custom_two_pem =
            root_store_with_custom_ca(None, Some(CustomCa::Pem(&two_pems))).unwrap();
        assert_eq!(custom_two_pem.len(), 2);
    }
}
