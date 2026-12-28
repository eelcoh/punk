use super::*;
use std::{net::TcpListener, thread};

fn transport_for(
    origin: &str,
    addresses: &[&str],
    allow: bool,
) -> Result<OtlpTransport, ConfigError> {
    let parsed = endpoint_url(origin)?;
    let client = Client::new(&[&parsed.origin.canonical()])
        .unwrap()
        .allow_private_ips(allow)
        .with_max_response_bytes(MAX_RESPONSE_BYTES);
    OtlpTransport::authorized(
        client,
        parsed,
        addresses.iter().map(|s| s.parse().unwrap()).collect(),
        vec![],
        allow,
    )
}

#[test]
fn policy_requires_private_opt_in_and_tls_for_public_destinations() {
    for private in [
        "127.0.0.1",
        "10.1.2.3",
        "172.16.0.1",
        "192.168.1.1",
        "::1",
        "fc00::1",
        "::ffff:127.0.0.1",
        "64:ff9b::10.1.2.3",
    ] {
        let ip = private.parse().unwrap();
        for scheme in [Scheme::Http, Scheme::Https] {
            assert_eq!(address_policy(scheme, ip, false), Err(ConfigError::Blocked));
            assert_eq!(address_policy(scheme, ip, true), Ok(()));
        }
    }
    for public in [
        "1.1.1.1",
        "93.184.216.34",
        "2001:4860:4860::8888",
        "::ffff:1.1.1.1",
    ] {
        for allow in [true, false] {
            assert_eq!(
                address_policy(Scheme::Http, public.parse().unwrap(), allow),
                Err(ConfigError::Plaintext)
            );
            assert_eq!(
                address_policy(Scheme::Https, public.parse().unwrap(), allow),
                Ok(())
            );
        }
    }
    assert!(matches!(
        OtlpTransport::new("http://1.1.1.1", "", true),
        Err(ConfigError::Plaintext)
    ));
}

#[test]
fn metadata_and_special_ranges_stay_blocked_even_with_opt_in() {
    for blocked in [
        "169.254.169.254",
        "10.0.2.100",
        "fe80::1",
        "::ffff:169.254.169.254",
        "64:ff9b::169.254.169.254",
        "64:ff9b:1::a9fe:a9fe",
        "::ffff:0:a00:264",
        "2002:a9fe:a9fe::",
        "0.0.0.0",
        "224.0.0.1",
        "100.64.0.1",
        "192.0.2.1",
        "::",
        "ff02::1",
        "fec0::1",
    ] {
        for scheme in [Scheme::Http, Scheme::Https] {
            assert_eq!(
                address_policy(scheme, blocked.parse().unwrap(), true),
                Err(ConfigError::Blocked),
                "{blocked}"
            );
        }
    }
}

#[test]
fn authorization_checks_every_resolved_address_port_and_bound() {
    assert!(matches!(
        transport_for(
            "http://collector.test:4318",
            &["127.0.0.1:4318", "1.1.1.1:4318"],
            true
        ),
        Err(ConfigError::Plaintext)
    ));
    assert!(matches!(
        transport_for(
            "https://collector.test:4318",
            &["1.1.1.1:4318", "169.254.169.254:4318"],
            true
        ),
        Err(ConfigError::Blocked)
    ));
    assert!(matches!(
        transport_for("https://collector.test:4318", &["1.1.1.1:443"], false),
        Err(ConfigError::Endpoint)
    ));
    assert!(transport_for("https://collector.test", &[], false).is_err());
    assert!(
        transport_for(
            "https://collector.test",
            &["1.1.1.1:443"; MAX_ADDRESSES + 1],
            false
        )
        .is_err()
    );
    let transport = transport_for("https://collector.test:4318", &["1.1.1.1:4318"], false).unwrap();
    let deduplicated = transport_for(
        "https://collector.test:4318",
        &["8.8.8.8:4318", "1.1.1.1:4318", "8.8.8.8:4318"],
        false,
    )
    .unwrap();
    assert_eq!(
        deduplicated.addresses,
        [
            "8.8.8.8:4318".parse().unwrap(),
            "1.1.1.1:4318".parse().unwrap()
        ]
    );
    assert_eq!(transport.port(), 4318);
    assert_eq!(
        transport.server_address(),
        &ServerAddress::new("collector.test").unwrap()
    );
    #[cfg(not(target_os = "hermit"))]
    assert_eq!(transport.grants(), vec![Grant::Connect(4318)]);
}

#[test]
fn endpoint_validation_does_not_echo_credentials_or_normalize_paths() {
    for invalid in [
        "",
        "ftp://collector.test",
        "https://user:fixture-private-token@collector.test",
        "https://collector.test?token=fixture-private-token",
        "https://collector.test/#fragment",
        "http://[::::]",
        "https://collector.test/\r\nAuthorization:x",
        "https://collector.test/a\\b",
    ] {
        let error = endpoint_url(invalid).err().unwrap();
        assert_eq!(error.to_string(), "invalid telemetry endpoint");
        assert!(!format!("{error:?}").contains("fixture-private-token"));
    }
    assert!(
        endpoint_url(&format!(
            "https://collector.test/{}",
            "x".repeat(MAX_ENDPOINT_BYTES)
        ))
        .is_err()
    );
    let transport =
        transport_for("https://collector.test/otel//", &["1.1.1.1:443"], false).unwrap();
    assert_eq!(transport.base, "/otel//");
}

#[test]
fn header_parser_is_bounded_decodes_once_and_refuses_injection_or_framing() {
    let headers = authentication_headers(
        "Authorization=Bearer%20fixture-private-token,x-key=a%2Cb%3Dc%25d+e",
    )
    .unwrap();
    assert_eq!(
        headers,
        [
            (
                "authorization".into(),
                "Bearer fixture-private-token".into()
            ),
            ("x-key".into(), "a,b=c%d+e".into())
        ]
    );
    for invalid in [
        "Authorization=abc,authorization=def",
        "x=%0d%0aHost:evil",
        "x=%00",
        "x=ok\r\n",
        "x=ok\t",
        "\nx=ok",
        "x=%7f",
        "x=%",
        "x=%GG",
        "x=%ff",
        "missing-equals",
        "=value",
        "x=ok;metadata",
        "Content-Length=1",
        "Host=evil",
        "Connection=upgrade",
        "Content-Type=text/plain",
        "Traceparent=abc",
        "Baggage=user%3Dalice",
        "tracestate=secret",
        "x=ok,",
    ] {
        assert_eq!(
            authentication_headers(invalid),
            Err(ConfigError::Headers),
            "{invalid}"
        );
    }
    assert_eq!(
        authentication_headers(&"x".repeat(MAX_HEADERS_BYTES + 1)),
        Err(ConfigError::Headers)
    );
    let many = (0..MAX_HEADERS + 1)
        .map(|i| format!("x-{i}=v"))
        .collect::<Vec<_>>()
        .join(",");
    assert_eq!(authentication_headers(&many), Err(ConfigError::Headers));
}

fn receiver(reply: Vec<u8>, delay: Duration) -> (u16, thread::JoinHandle<Vec<u8>>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let worker = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(2)))
            .unwrap();
        let mut wire = Vec::new();
        let mut chunk = [0; 4096];
        loop {
            let n = stream.read(&mut chunk).unwrap();
            if n == 0 {
                break;
            }
            wire.extend_from_slice(&chunk[..n]);
            if let Some(end) = find_header_end(&wire) {
                let head = String::from_utf8_lossy(&wire[..end]);
                let len = head
                    .lines()
                    .find_map(|line| line.strip_prefix("Content-Length: "))
                    .unwrap()
                    .parse::<usize>()
                    .unwrap();
                if wire.len() >= end + 4 + len {
                    break;
                }
            }
        }
        thread::sleep(delay);
        let _ = stream.write_all(&reply);
        wire
    });
    (port, worker)
}

#[test]
fn sends_json_to_pinned_address_with_auth_and_exact_signal_paths() {
    for signal in [Signal::Traces, Signal::Metrics] {
        let (port, server) = receiver(
            b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}".to_vec(),
            Duration::ZERO,
        );
        // collector.test is never resolved: the startup-pinned address is used.
        let endpoint = format!("http://collector.test:{port}/otel/");
        let addr = format!("127.0.0.1:{port}");
        let mut transport = transport_for(&endpoint, &[&addr], true).unwrap();
        transport.headers =
            authentication_headers("Authorization=Bearer%20fixture-private-token").unwrap();
        Transport::send(
            &mut transport,
            signal,
            "{}",
            Instant::now() + Duration::from_secs(1),
        )
        .unwrap();
        let wire = String::from_utf8(server.join().unwrap()).unwrap();
        assert!(wire.starts_with(&format!("POST /otel{} HTTP/1.1\r\n", signal.path())));
        assert!(wire.contains(&format!("Host: collector.test:{port}\r\n")));
        assert!(wire.contains("Content-Type: application/json\r\n"));
        assert!(wire.contains("authorization: Bearer fixture-private-token\r\n"));
        assert!(wire.ends_with("\r\n\r\n{}"));
    }
}

#[test]
fn rejects_redirects_and_discards_collector_error_details() {
    let (port, server) = receiver(b"HTTP/1.1 302 Found\r\nLocation: http://169.254.169.254/fixture-private-token\r\nContent-Length: 0\r\n\r\n".to_vec(), Duration::ZERO);
    let mut transport = OtlpTransport::new(&format!("http://127.0.0.1:{port}"), "", true).unwrap();
    let result = Transport::send(
        &mut transport,
        Signal::Traces,
        "{}",
        Instant::now() + Duration::from_secs(1),
    );
    assert_eq!(result, Err(SendFailed));
    assert!(!format!("{result:?}").contains("fixture-private-token"));
    server.join().unwrap();
}

#[test]
fn caller_deadline_bounds_io_and_invalid_tls_cannot_receive_auth() {
    let (port, server) = receiver(
        b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}".to_vec(),
        Duration::from_millis(150),
    );
    let mut transport = OtlpTransport::new(&format!("http://127.0.0.1:{port}"), "", true).unwrap();
    assert_eq!(
        Transport::send(
            &mut transport,
            Signal::Traces,
            "{}",
            Instant::now() + Duration::from_millis(40)
        ),
        Err(SendFailed)
    );
    server.join().unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(1)))
            .unwrap();
        let mut wire = [0; 4096];
        let n = stream.read(&mut wire).unwrap();
        stream.write_all(b"HTTP/1.1 200 OK\r\n\r\n").unwrap();
        assert!(!String::from_utf8_lossy(&wire[..n]).contains("fixture-private-token"));
    });
    let mut transport = OtlpTransport::new(
        &format!("https://127.0.0.1:{port}"),
        "Authorization=fixture-private-token",
        true,
    )
    .unwrap();
    assert_eq!(
        Transport::send(
            &mut transport,
            Signal::Traces,
            "{}",
            Instant::now() + Duration::from_secs(1)
        ),
        Err(SendFailed)
    );
    server.join().unwrap();
}

#[test]
fn rejects_expired_oversized_and_partially_rejected_exports() {
    let mut transport = OtlpTransport::new("http://127.0.0.1:9", "", true).unwrap();
    assert_eq!(
        Transport::send(&mut transport, Signal::Metrics, "{}", Instant::now()),
        Err(SendFailed)
    );
    assert_eq!(
        Transport::send(
            &mut transport,
            Signal::Metrics,
            &"x".repeat(MAX_PAYLOAD_BYTES + 1),
            Instant::now() + Duration::from_secs(1)
        ),
        Err(SendFailed)
    );
    for body in [
        br#"{"partialSuccess":{"rejectedSpans":"1","errorMessage":"fixture-private-token"}}"#
            .as_slice(),
        b"[]",
        b"{bad",
        br#"{"partialSuccess":{"rejectedSpans":-1}}"#,
    ] {
        assert_eq!(response_success(Signal::Traces, body), Err(SendFailed));
    }
    assert_eq!(
        response_success(
            Signal::Metrics,
            br#"{"partialSuccess":{"rejectedDataPoints":"2"}}"#
        ),
        Err(SendFailed)
    );
    assert_eq!(
        response_success(
            Signal::Traces,
            br#"{"partialSuccess":{"rejectedSpans":"0"}}"#
        ),
        Ok(())
    );
    assert_eq!(
        response_success(
            Signal::Traces,
            &format!("{}0{}", "[".repeat(500), "]".repeat(500)).into_bytes()
        ),
        Err(SendFailed)
    );
}

#[test]
#[ignore = "test/telemetry-collector.sh supplies an isolated official Collector endpoint on stdin"]
fn exports_to_official_collector() {
    use punk_server_telemetry::{
        Context, Method, Operation, ParentMode, ServiceName, Span, SpanId, StatusCode, TraceId,
        TraceParent,
    };
    use punk_server_telemetry_runtime::{Exporter, Shutdown};
    let mut endpoint = String::new();
    std::io::stdin().read_to_string(&mut endpoint).unwrap();
    let transport = OtlpTransport::new(
        endpoint.trim(),
        "x-collector-token=fixture-private-token",
        true,
    )
    .unwrap();
    let (recorder, exporter) = Exporter::start(
        ServiceName::new("punk-http-transport-fixture").unwrap(),
        transport,
    )
    .unwrap();
    let span = Span::new(
        Context::request(
            TraceParent {
                trace_id: TraceId::from_bytes([0x96; 16]).unwrap(),
                span_id: SpanId::from_bytes([0x97; 8]).unwrap(),
                sampled: true,
            },
            None,
            ParentMode::Link,
        ),
        Operation::HttpServer {
            method: Method::Get,
            status: StatusCode::new(200).unwrap(),
        },
        1_800_000_000_000_000_001,
        1_800_000_000_000_000_003,
        None,
    )
    .unwrap();
    recorder.request(
        Method::Get,
        StatusCode::new(200).unwrap(),
        Duration::from_millis(5),
        None,
    );
    assert!(recorder.span(span));
    assert_eq!(exporter.shutdown(), Shutdown::Completed);
    assert_eq!(recorder.stats().failed_exports, 0);
}
